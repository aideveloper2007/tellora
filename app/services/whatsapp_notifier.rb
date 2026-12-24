# frozen_string_literal: true

# WhatsApp messages from the platform's own WhatsApp Business number (Meta WhatsApp Cloud API).
# One number sends for every store; each message names the store.
#
#   WhatsappNotifier.enabled?                                   # both server settings present
#   WhatsappNotifier.phone('98765 43210')                       # => "919876543210" (nil when not a phone)
#   WhatsappNotifier.send_template(to: '919876543210', template: 'order_confirmed', params: [...])
#
# Server settings (.env next to docker-compose.yml, never in the code):
#   WHATSAPP_TOKEN             permanent access token of the Meta system user
#   WHATSAPP_PHONE_NUMBER_ID   "Phone number ID" from WhatsApp Manager -> API setup
#   WHATSAPP_LANGUAGE          language code the templates were approved in (default "en")
#   WHATSAPP_COUNTRY_CODE      added to 10-digit numbers (default "91", India)
#
# Business-started messages must use templates approved by Meta (see the message texts in
# WhatsappOrderNotificationJob). A message Meta refuses for good (wrong number, template not
# approved) raises Rejected and is not retried; a network or Meta-side problem raises Failed and
# the job tries again later.
class WhatsappNotifier
  API_VERSION = 'v21.0'
  TIMEOUT = 15 # seconds

  class Failed < StandardError; end
  class Rejected < StandardError; end

  class << self
    def enabled?
      ENV['WHATSAPP_TOKEN'].present? && ENV['WHATSAPP_PHONE_NUMBER_ID'].present?
    end

    # The number in WhatsApp's form (country code + number, digits only), or nil
    def phone(value)
      digits = value.to_s.gsub(/\D/, '')
      digits = digits.delete_prefix('00') # 0091 98765 43210
      code = ENV.fetch('WHATSAPP_COUNTRY_CODE', '91').to_s.gsub(/\D/, '')
      digits = digits.delete_prefix('0') if digits.length == 11 && digits.start_with?('0') # 098765 43210
      digits = "#{code}#{digits}" if digits.length == 10
      digits.length.between?(11, 15) ? digits : nil
    end

    # params: the template's {{1}}, {{2}}, ... in order
    def send_template(to:, template:, params:)
      raise Rejected, 'WhatsApp is not set up on this server' unless enabled?

      number = phone(to)
      raise Rejected, "not a phone number: #{to.inspect}" unless number

      body = {
        messaging_product: 'whatsapp',
        to: number,
        type: 'template',
        template: {
          name: template,
          language: { code: ENV.fetch('WHATSAPP_LANGUAGE', 'en') },
          components: [{ type: 'body', parameters: params.map { |p| { type: 'text', text: clean(p) } } }]
        }
      }
      response = HTTParty.post("https://graph.facebook.com/#{API_VERSION}/#{ENV.fetch('WHATSAPP_PHONE_NUMBER_ID')}/messages",
                               headers: { 'Authorization' => "Bearer #{ENV.fetch('WHATSAPP_TOKEN')}",
                                          'Content-Type' => 'application/json' },
                               body: body.to_json, timeout: TIMEOUT)
      return response.parsed_response if response.success?

      message = response.parsed_response.is_a?(Hash) ? response.parsed_response.dig('error', 'message') : nil
      error = "#{template} to #{number}: #{response.code} #{message}".strip
      # 429 (too many) and 5xx are Meta-side and worth retrying; other 4xx will not get better
      raise Failed, error if response.code == 429 || response.code >= 500

      raise Rejected, error
    rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, Errno::ECONNREFUSED, Errno::ECONNRESET => e
      raise Failed, "#{template}: #{e.class} - #{e.message}"
    end

    private

    # Template values: one line, no tabs, no runs of 4+ spaces (Meta refuses those), not empty
    def clean(value)
      text = value.to_s.gsub(/[\r\n\t]+/, ' ').gsub(/ {4,}/, '   ').strip
      text.presence || '-'
    end
  end
end
