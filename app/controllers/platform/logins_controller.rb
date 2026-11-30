# frozen_string_literal: true

module Platform
  # "Log in" on the main site. Each store has its own admin on its own address
  # (<name>.<platform domain>/admin), so the owner types their store's name (or its
  # address) and is sent there to sign in.
  class LoginsController < BaseController
    # GET /login
    def new; end

    # POST /login
    def create
      name = store_name_from(params[:store])
      store = name && Spree::Store.find_by(code: name)

      unless store
        flash.now[:alert] = "We couldn't find that store. Type the name of your store, for example yourstore"
        @store = params[:store].to_s.strip
        return render :new, status: :unprocessable_entity
      end

      redirect_to "#{store_address(name)}/admin", allow_other_host: true
    end

    private

    # "yourstore", "yourstore.tellora.store" or "https://yourstore.tellora.store/..." -> "yourstore"
    def store_name_from(value)
      text = value.to_s.strip.downcase.sub(%r{\Ahttps?://}, '').split('/').first.to_s
      domain = TenantResolver.platform_domains.first.to_s.downcase
      text = text.delete_suffix(".#{domain}") if domain.present?
      text = text.split(':').first.to_s
      text.match?(StoreBuild::SUBDOMAIN_FORMAT) ? text : nil
    end

    # https://<name>.<platform domain>[:port]  (port kept for local testing)
    def store_address(name)
      domain = TenantResolver.platform_domains.first || request.host
      port = [80, 443].include?(request.port) ? '' : ":#{request.port}"
      "#{request.protocol}#{name}.#{domain}#{port}"
    end
  end
end
