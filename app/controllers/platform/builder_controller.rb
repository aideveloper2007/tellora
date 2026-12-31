# frozen_string_literal: true

module Platform
  # The Lovable-style builder, on the store's own address (/tellora/builder).
  # Owner only: chat on the left asks the AI for design changes, the live store
  # on the right reloads when a change is applied, and Publish makes the store public.
  # The store's favicon follows its colours: drawn again after every design or colour change,
  # and changed in the chat ("favicon letter T", "favicon colour black"), see StoreFavicon.
  class BuilderController < ActionController::Base
    layout false

    # A builder change not finished after this long is treated as lost
    LOST_AFTER = 10.minutes
    protect_from_forgery with: :exception

    before_action :load_build
    before_action :require_owner

    # GET /tellora/builder
    def show
      @store_url = request.base_url
      theme = Spree::Store.find_by(id: @build.store_id)&.themes&.find_by(default: true)
      @design_state = design_state(theme)
      @design = @design_state == 'own' ? DesignEngine::StoreDesign.summary(theme) : nil
      @design_state = 'none' if @design_state == 'own' && @design.nil?
      # First visit after the store is built: the owner chooses from 4 designs
      @offer_choices = @design_state == 'own' && !DesignEngine::StoreDesign.picked?(theme)
      @photos = theme ? photo_slots(theme) : []
    end

    # POST /tellora/builder/style  The store's own design, changed by the owner. No AI, about a second.
    #   { new_design: true }      another design made for the store (DesignEngine)
    #   { colour: "#2f5d46" }     the owner's main colour; the palette is worked out from it
    #   { fonts: "lora_lato" }    one of the font pairings offered for the store
    #   { family: "warm_artisan" } older stores: switch the hand-built style family
    #   { choices: true }          4 designs to choose from (the current one + 3 personalities),
    #                              each shown live on the home page with ?tl_design=<token>
    #   { choice: 2, version: "…" } use one of the designs on offer
    #   { dismiss_choices: true }  the owner closed the picker and keeps the design they have
    # A store showing an uploaded or copied design goes back to a Tellora design on "New design".
    def style
      store = Spree::Store.find(@build.store_id)
      theme = store.themes.find_by(default: true)
      return render(json: { error: 'Your store has no design yet.' }, status: :conflict) unless theme.is_a?(Spree::Themes::GenAi)

      if params[:choices].present?
        return render(json: { choices: DesignEngine::StoreDesign.offer_choices!(store: store, theme: theme) })
      end
      if params[:dismiss_choices].present?
        DesignEngine::StoreDesign.dismiss_choices!(theme)
        return render(json: { ok: true })
      end

      message =
        if params.key?(:choice)
          spec = DesignEngine::StoreDesign.use_choice!(store: store, theme: theme, version: params[:version].to_s, index: params[:choice].to_i)
          "Your store now uses the #{DesignEngine::Personality::LABELS[spec['personality'].to_s] || 'Editorial'} design. Your products, text and photos are unchanged; you can still change colours and fonts."
        elsif params[:new_design].present?
          CustomDesign.remove!(theme)
          MirrorDesign.remove!(store, theme)
          DesignEngine::StoreDesign.redesign!(store.code)
          theme.reload
          'Your store has a new design: new colours, fonts and shapes. Your products, text and photos are unchanged.'
        elsif params[:colour].present?
          DesignEngine::StoreDesign.recolour!(store: store, theme: theme, accent: params[:colour].to_s.strip)
          'Done. The new colour is on every page of your store.'
        elsif params[:fonts].present?
          pair = DesignEngine::StoreDesign.refont!(store: store, theme: theme, fonts: params[:fonts].to_s)
          "Done. Your store now uses #{pair[:display] == pair[:body] ? pair[:display] : "#{pair[:display]} and #{pair[:body]}"}."
        elsif StyleFamily.known?(params[:family].to_s)
          CustomDesign.remove!(theme)
          MirrorDesign.remove!(store, theme)
          PagePlan.switch_family!(theme: theme, store: store, family: params[:family].to_s)
          "Your store now uses the #{StyleFamily::FAMILIES.dig(params[:family].to_s, :name)} style."
        else
          return render(json: { error: 'Choose what to change.' }, status: :unprocessable_entity)
        end

      StoreFavicon.later(store) # the favicon follows the new colours
      render json: { message: message, design: DesignEngine::StoreDesign.summary(theme) }
    rescue DesignEngine::StoreDesign::Refused => e
      render json: { error: e.message }, status: :unprocessable_entity
    rescue StandardError => e
      Rails.logger.error("[Builder] design change failed: #{e.class} - #{e.message}")
      render json: { error: 'The design could not be changed. Please try again.' }, status: :internal_server_error
    end

    # POST /tellora/builder/design  (multipart: file = .zip of the site, or one .html file)
    # The owner's own design becomes the home page, exactly as their designer made it.
    def design
      store = Spree::Store.find(@build.store_id)
      theme = store.themes.find_by(default: true)
      return render(json: { error: 'Your store has no design yet.' }, status: :conflict) unless theme.is_a?(Spree::Themes::GenAi)

      details = CustomDesign.install!(store, theme, params[:file])
      StoreFavicon.later(store) # the favicon follows the design's colours
      message =
        if details[:products].to_i.positive?
          "Your design is live. Its product grid now shows your products (#{details[:products]} places)."
        else
          'Your design is live. We could not find a product grid in it, so it shows exactly as uploaded.'
        end
      render json: { message: message, products: details[:products].to_i }
    rescue CustomDesign::Invalid => e
      render json: { error: e.message }, status: :unprocessable_entity
    rescue StandardError => e
      Rails.logger.error("[Builder] design upload failed: #{e.class} - #{e.message}")
      render json: { error: 'Your design could not be added. Please try again.' }, status: :internal_server_error
    end

    # POST /tellora/builder/refine  { feedback: "..." }
    def refine
      feedback = params[:feedback].to_s.strip
      return render(json: { error: 'Describe the change you want.' }, status: :unprocessable_entity) if feedback.length < 3

      # The favicon: "favicon letter T", "favicon colour black", "undo favicon" (StoreFavicon)
      if (favicon = favicon_edit(feedback))
        return render json: { applied: favicon[:changed], message: favicon[:reply] }
      end

      # An uploaded or copied design: "replace X with Y", "remove X", "undo" change its words
      # right away (CustomDesign.edit_text!)
      if (text_edit = custom_text_edit(feedback))
        return render json: { applied: text_edit[:changed], message: text_edit[:reply] }
      end

      clear_lost_change
      return render(json: { error: 'A change is already in progress. Please wait for it to finish.' }, status: :conflict) if @build.pending_theme_api_id.present?

      feedback = feedback[0, 500]
      # Page changes (sections, product counts, words) are done here in seconds, and so are
      # colours and fonts of a store with a design of its own; for other stores colours,
      # fonts and mood go to the design AI as before.
      edit = page_edit(feedback)
      StoreFavicon.later(Spree::Store.find(@build.store_id)) if edit && edit[:design] # colours changed in the chat
      if edit && edit[:kind] != 'design'
        design_request = edit[:design_request]
        unless design_request
          return render json: { applied: edit[:changed], message: edit[:reply], design: edit[:design] }.compact
        end

        theme_id = start_refinement(design_request)
        @build.update!(pending_theme_api_id: theme_id)
        return render json: { theme_id: theme_id, applied: edit[:changed], message: edit[:reply] }
      end

      theme_id = start_refinement(feedback)
      @build.update!(pending_theme_api_id: theme_id)
      render json: { theme_id: theme_id }
    rescue StandardError => e
      Rails.logger.error("[Builder] refine failed: #{e.class} - #{e.message}")
      render json: { error: 'The design service could not start this change. Please try again.' }, status: :bad_gateway
    end

    # GET /tellora/builder/refine/:theme_id  (polled until the change is applied)
    def refine_status
      theme_id = params[:theme_id].to_s
      return render(json: { state: 'applied' }) if theme_id == @build.theme_api_id
      return render(json: { state: 'unknown' }, status: :not_found) unless theme_id == @build.pending_theme_api_id

      status = theme_service.get_theme_status(theme_id: theme_id)
      case status['status'].to_s
      when 'completed'
        apply_once(theme_id, status['theme_data'])
        render json: { state: 'applied' }
      when 'failed', 'error'
        StoreBuild.where(id: @build.id, pending_theme_api_id: theme_id).update_all(pending_theme_api_id: nil)
        render json: { state: 'failed', error: 'This change could not be designed. Try describing it differently.' }
      else
        if change_lost?
          # Still not finished after LOST_AFTER: lost (for example the design service restarted)
          StoreBuild.where(id: @build.id, pending_theme_api_id: theme_id).update_all(pending_theme_api_id: nil)
          render json: { state: 'failed', error: 'This change was interrupted. Please ask again.' }
        else
          render json: { state: 'working' }
        end
      end
    rescue StandardError => e
      Rails.logger.error("[Builder] refine status failed: #{e.class} - #{e.message}")
      StoreBuild.where(id: @build.id, pending_theme_api_id: theme_id).update_all(pending_theme_api_id: nil)
      render json: { state: 'failed', error: 'The change could not be applied. Please try again.' }
    end

    # GET /tellora/builder/photos  the photo places of the page now (after a chat change)
    def photos
      theme = Spree::Store.find_by(id: @build.store_id)&.themes&.find_by(default: true)
      render json: { photos: theme ? photo_slots(theme) : [] }
    end

    # POST /tellora/builder/photo  (multipart)
    #   { slot: "hero", file: <photo> }  the owner's own photo for a place on the home page
    #   { slot: "hero", remove: 1 }      take the photo off
    # Answers with the updated list of photo places (what the Photos panel shows).
    def photo
      store = Spree::Store.find(@build.store_id)
      theme = store.themes.find_by(default: true)
      return render(json: { error: 'Your store has no design yet.' }, status: :conflict) unless theme

      slot = params[:slot].to_s
      return render(json: { error: 'Unknown photo place.' }, status: :unprocessable_entity) unless PagePlan::PHOTO_SLOTS.include?(slot)

      message =
        if params[:remove].present?
          PagePlan.remove_photo!(theme, slot)
          'The photo was removed.'
        else
          PagePlan.attach_owner_photo!(theme, slot, params[:file])
          'Your photo is on the page.'
        end
      store.touch
      render json: { message: message, photos: photo_slots(theme.reload) }
    rescue ArgumentError => e
      render json: { error: e.message }, status: :unprocessable_entity
    rescue StandardError => e
      Rails.logger.error("[Builder] photo upload failed: #{e.class} - #{e.message}")
      render json: { error: 'The photo could not be saved. Please try again.' }, status: :internal_server_error
    end

    # POST /tellora/builder/publish
    def publish
      @build.publish!
      redirect_to '/', notice: "#{@build.store_name} is live."
    end

    private

    # A change still "in progress" after LOST_AFTER was lost (for example when the design
    # service restarted). It is cleared so the owner can ask again.
    def clear_lost_change
      return unless @build.pending_theme_api_id.present? && change_lost?

      Rails.logger.info("[Builder] clearing lost change #{@build.pending_theme_api_id} for #{@build.tenant_code}")
      StoreBuild.where(id: @build.id, pending_theme_api_id: @build.pending_theme_api_id).update_all(pending_theme_api_id: nil)
      @build.pending_theme_api_id = nil
    end

    # pending_theme_api_id is set together with updated_at when a change starts
    def change_lost?
      @build.updated_at.nil? || @build.updated_at < LOST_AFTER.ago
    end

    # What the Design panel shows:
    #   custom  the owner's uploaded HTML is the home page
    #   copied  the design copied from the owner's old store ("Move my store")
    #   own     the store's own Tellora design (colours, fonts and shapes can be changed)
    #   none    an older store without a design of its own yet
    def design_state(theme)
      return 'none' unless theme
      return 'custom' if CustomDesign.for(theme)
      return 'copied' if MirrorDesign.for(theme)

      DesignEngine::Spec.for(theme) ? 'own' : 'none'
    end

    # The photo places of the page as it is now (only those its sections use), with the
    # photo in each: [{ 'slot', 'label', 'url', 'owner' }]
    def photo_slots(theme)
      sections = PageLayout.read(theme)
      types = sections.map { |s| s['type'] }
      images = PagePlan.images(theme)
      slots = []
      slots << ['hero', 'Top photo'] if types.include?('hero')
      if (slider = sections.find { |s| s['type'] == 'slider' })
        count = Array(slider['slides']).size.positive? ? Array(slider['slides']).size : 4
        (1..count).each { |n| slots << ["slide_#{n}", "Slide #{n}"] }
      end
      slots << ['story', 'Story photo'] if types.include?('story') && (DesignEngine::Spec.for(theme)&.dig('sections')&.find { |x| x['type'] == 'story' }&.dig('variant') != 'intro')
      slots << ['banner', 'Banner photo'] if types.include?('banner')
      slots << ['look', 'Shop the look photo'] if types.include?('look')
      if (brands = sections.find { |s| s['type'] == 'brands' })
        Array(brands['items']).each_with_index { |item, i| slots << ["brand_#{i + 1}", "Logo: #{item['name']}"] }
      end
      slots.map do |slot, label|
        record = images[slot]
        { 'slot' => slot, 'label' => label, 'url' => record && photo_thumb(record),
          'owner' => record&.source_url == PagePlan::OWNER_SOURCE }
      end
    end

    def photo_thumb(record)
      helpers = Rails.application.routes.url_helpers
      helpers.rails_representation_path(record.image.variant(resize_to_limit: [320, 320]), only_path: true)
    rescue StandardError
      Rails.application.routes.url_helpers.rails_blob_path(record.image, only_path: true)
    end

    def load_build
      @build = StoreBuild.for_tenant(Apartment::Tenant.current)
      head :not_found unless @build
    end

    def require_owner
      user = request.env['warden']&.user(Spree.user_class.model_name.singular_route_key.to_sym)
      return if @build.owner?(user)

      respond_to do |format|
        format.json { head :unauthorized }
        format.any  { redirect_to '/user/sign_in' }
      end
    end

    # Ask the AI to refine the current design. If the design service no longer has it
    # (for example after a restart), design again from the description plus the change.
    def start_refinement(feedback)
      if @build.theme_api_id.present?
        begin
          result = theme_service.refine_theme(theme_id: @build.theme_api_id, feedback: feedback)
          return result['theme_id'] if result['theme_id'].present?
        rescue StandardError => e
          Rails.logger.info("[Builder] refine not available (#{e.message}), regenerating with the requested change")
        end
      end

      result = theme_service.generate_theme(
        store_type: "#{@build.prompt}. Requested design changes: #{feedback}".truncate(600),
        requirements: { 'store_name' => @build.store_name, 'description' => @build.prompt },
        use_real_llm: true
      )
      result['theme_id'].presence or raise 'The design service did not return a theme id'
    end

    # A favicon change typed in the chat ({ changed:, reply: }), or nil (not about the favicon)
    def favicon_edit(feedback)
      StoreFavicon.command(Spree::Store.find(@build.store_id), feedback[0, 500])
    rescue StandardError => e
      Rails.logger.error("[Builder] favicon change failed: #{e.class} - #{e.message}")
      { changed: false, reply: 'The favicon could not be changed. Please try again.' }
    end

    # A text change on a store showing an uploaded or copied design, or nil (not such a store,
    # or not a text change)
    def custom_text_edit(feedback)
      store = Spree::Store.find(@build.store_id)
      theme = store.themes.find_by(default: true)
      return nil unless theme && CustomDesign.for(theme)

      CustomDesign.edit_text!(store, theme, feedback[0, 500])
    end

    # Asks the page editor about the request (stores with a style family only).
    # nil: no answer, or not a page change -> the design AI handles it.
    def page_edit(feedback)
      store = Spree::Store.find(@build.store_id)
      theme = store.themes.find_by(default: true)
      return nil unless theme.is_a?(Spree::Themes::GenAi) && PagePlan.family_of(theme)
      return nil if CustomDesign.for(theme) || MirrorDesign.for(theme)

      PageEditor.new(store: store, theme: theme, build: @build).call(feedback)
    end

    # Apply a finished design exactly once, even if the page polls twice at the same moment
    def apply_once(theme_id, theme_data)
      claimed = StoreBuild.where(id: @build.id, pending_theme_api_id: theme_id).update_all(pending_theme_api_id: nil)
      return unless claimed == 1

      store = Spree::Store.find(@build.store_id)
      ThemeApplier.new(store: store, store_name: @build.store_name, prompt: @build.prompt).apply!(theme_data)
      @build.update_columns(theme_api_id: theme_id)
      StoreFavicon.later(store) # the favicon follows the new design's colours
    end

    def theme_service
      @theme_service ||= GenaiThemeService.new(tenant_id: @build.tenant_code, user_id: @build.admin_user_id)
    end
  end
end