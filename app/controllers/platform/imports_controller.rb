# frozen_string_literal: true

module Platform
  # "Move my store", two ways:
  #
  #   1. By web address (SiteMove): the owner types their store's address. Its design is copied
  #      exactly and its products are read; the preview page shows their live site next to the
  #      copy. When they accept it, they create their account and the store is built with that
  #      design and their own products.
  #   2. By screenshots (ScreenshotImport + MirrorDesign), for a site that cannot be copied.
  #
  # They connect their own domain later, from the Domain screen, once they are happy with it.
  #
  # Kept in the session:
  #   session[:site_moves]   = [id, ...]                  copies started in this browser (only they can see them)
  #   session[:store_import] = { 'move' => id } or { 'dir' => dir }   until the account is created
  class ImportsController < BaseController
    MAX_MOVES_IN_SESSION = 5

    before_action :load_own_move, only: %i[show move_status preview use]

    # GET /move
    def new; end

    # POST /move/copy  (web address)
    def copy
      raise SiteMove::Invalid, 'Please confirm that this is your store (or that you have the right to use its design)' unless params[:rights] == '1'

      id = SiteMove.start(params[:address], request.remote_ip)
      session[:site_moves] = (Array(session[:site_moves]) + [id]).last(MAX_MOVES_IN_SESSION)
      redirect_to platform_import_move_path(id)
    rescue SiteMove::Invalid => e
      flash.now[:alert] = e.message
      @address = params[:address]
      render :new, status: :unprocessable_entity
    end

    # GET /move/:id  progress, then the original and the copy side by side
    def show
      @status = SiteMove.status(@id)
    end

    # GET /move/:id/status  (polled by the preview page)
    def move_status
      status = SiteMove.status(@id) || {}
      render json: status.slice('state', 'url', 'error', 'summary')
    end

    # GET /move/:id/preview/:name  pictures of the original, the copy and the differences
    def preview
      path = SiteMove.preview_file(@id, "#{params[:name]}.jpg")
      return head(:not_found) unless path

      expires_in 1.hour, public: false
      send_file path, type: 'image/jpeg', disposition: 'inline'
    end

    # POST /move/:id/use  the owner accepts the copy -> account form
    def use
      return redirect_to(platform_import_move_path(@id)) unless SiteMove.ready?(@id)

      session[:store_import] = { 'move' => @id }
      host = URI.parse(SiteMove.status(@id)['url'].to_s).host.to_s.sub(/\Awww\./, '')
      session[:store_prompt] = "Moving my store #{host} (design copied from my live store)".truncate(480)
      redirect_to platform_signup_path
    end

    # POST /move  (screenshots)
    def create
      unless params[:rights] == '1'
        raise ScreenshotImport::Invalid, 'Please confirm that this is your design (or that you have the right to use it)'
      end

      dir = ScreenshotImport.save_uploads(params[:desktop], params[:mobile].presence)
      session[:store_import] = { 'dir' => dir }
      session[:store_prompt] = 'Moving my store to Tellora (design rebuilt from my screenshots)'
      redirect_to platform_signup_path
    rescue ScreenshotImport::Invalid => e
      flash.now[:alert] = e.message
      render :new, status: :unprocessable_entity
    end

    # The store being moved in this session (used by StoreBuildsController), or nil
    def self.pending(session)
      import = session[:store_import]
      return nil unless import.is_a?(Hash)
      return import if import['move'] && SiteMove.ready?(import['move'])
      return import if import['dir'] && ScreenshotImport.valid_dir?(import['dir'])

      nil
    end

    private

    # Only the browser that started a copy can see it
    def load_own_move
      @id = params[:id].to_s
      head :not_found unless Array(session[:site_moves]).include?(@id) && SiteMove.valid_id?(@id)
    end
  end
end