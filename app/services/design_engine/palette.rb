# frozen_string_literal: true

module DesignEngine
  # Builds a store's full colour palette from one or two colours, with maths instead of AI.
  #
  #   DesignEngine::Palette.build(accent: '#2f5d46', background: '#f8fafb')
  #   DesignEngine::Palette.build(accent: '#6b3e26', tone: 'light')
  #   DesignEngine::Palette.build(accent: '#2f6bff', tone: 'dark')
  #
  # Returns the colour roles every section and Spree page uses:
  #   background  page background
  #   surface     cards, panels
  #   muted       quiet bands (steps, reviews)
  #   ink         main text            (contrast with background >= 7:1)
  #   ink_soft    secondary text       (contrast with background >= 4.5:1)
  #   line        borders, dividers
  #   accent      button fill, highlights (kept as the colour asked for)
  #   accent_dark hover state of accent
  #   on_accent   text on accent       (contrast with accent >= 4.5:1)
  #   accent_soft light tint of accent (badges, selected states)
  #   link        accent shade for text links (contrast with background >= 4.5:1)
  #
  # Colours are worked out in OKLCH (perceptual lightness, chroma, hue), checked against
  # the WCAG contrast rules and pulled back inside the sRGB range screens can show.
  module Palette
    HEX = /\A#?(\h{6}|\h{3})\z/

    module_function

    # accent:     the main colour (buttons, links). Required.
    # background: page colour wished by the owner (e.g. "snow white"), optional
    # tone:       'light' (default) or 'dark' page, when no background is given
    def build(accent:, background: nil, tone: 'light')
      accent_lch = to_oklch(hex!(accent))
      if background && hex?(background)
        bg = normalize(background)
        tone = luminance(bg) < 0.18 ? 'dark' : 'light'
      else
        bg = tone == 'dark' ? from_oklch(0.18, [accent_lch[1] * 0.12, 0.02].min, accent_lch[2]) : from_oklch(0.975, [accent_lch[1] * 0.08, 0.012].min, accent_lch[2])
      end
      bg_lch = to_oklch(bg)
      hue = accent_lch[2]
      dark = tone == 'dark'

      surface = dark ? shift(bg_lch, 0.05) : shift(bg_lch, [1 - bg_lch[0], 0.02].min)
      muted = dark ? shift(bg_lch, 0.03) : shift(bg_lch, -0.025)
      ink = readable(from_oklch(dark ? 0.95 : 0.24, 0.025, hue), bg, 7.0)
      ink_soft = readable(from_oklch(dark ? 0.78 : 0.48, 0.03, hue), bg, 4.5)
      line = dark ? shift(bg_lch, 0.12) : shift(bg_lch, -0.09)

      # The accent stays the colour asked for (bright yellow stays bright yellow) as the fill
      # of buttons; its text colour is white or near-black, whichever reads better.
      accent_hex = normalize(accent)
      on_accent = best_text_on(accent_hex)
      accent_hex = readable(accent_hex, on_accent, 4.5)
      accent_dark = dark ? shift(to_oklch(accent_hex), 0.08) : shift(to_oklch(accent_hex), -0.08)
      accent_soft = mix(accent_hex, bg, dark ? 0.78 : 0.86)
      # Text links in the accent colour must read on the page, so they get their own shade
      link = readable(accent_hex, bg, 4.5)

      {
        'background' => bg,
        'surface' => surface,
        'muted' => muted,
        'ink' => ink,
        'ink_soft' => ink_soft,
        'line' => line,
        'accent' => accent_hex,
        'accent_dark' => accent_dark,
        'on_accent' => on_accent,
        'accent_soft' => accent_soft,
        'link' => link,
        'tone' => dark ? 'dark' : 'light'
      }
    end

    # ---- contrast ----------------------------------------------------------------

    # WCAG contrast ratio of two colours (1..21)
    def contrast(a, b)
      la = luminance(a)
      lb = luminance(b)
      (([la, lb].max + 0.05) / ([la, lb].min + 0.05)).round(2)
    end

    def luminance(hex)
      r, g, b = rgb(hex).map { |c| linear(c / 255.0) }
      (0.2126 * r) + (0.7152 * g) + (0.0722 * b)
    end

    # White or near-black, whichever reads better on the colour
    def best_text_on(hex)
      contrast(hex, '#ffffff') >= contrast(hex, '#111111') ? '#ffffff' : '#111111'
    end

    # Moves the colour's lightness away from the other colour until the contrast is reached
    def readable(hex, against, ratio)
      lch = to_oklch(hex)
      direction = luminance(against) > 0.18 ? -1 : 1
      40.times do
        candidate = from_oklch(*lch)
        return candidate if contrast(candidate, against) >= ratio

        lch = [(lch[0] + (direction * 0.02)).clamp(0.0, 1.0), lch[1], lch[2]]
      end
      from_oklch(*lch)
    end

    # ---- colour helpers ------------------------------------------------------------

    def hex?(value)
      value.to_s.strip.match?(HEX)
    end

    def hex!(value)
      raise ArgumentError, "Not a colour: #{value.inspect}" unless hex?(value)

      normalize(value)
    end

    def normalize(value)
      h = value.to_s.strip.delete('#').downcase
      h = h.chars.map { |c| c * 2 }.join if h.length == 3
      "##{h}"
    end

    def rgb(hex)
      normalize(hex).delete('#').scan(/../).map { |part| part.to_i(16) }
    end

    def mix(a, b, amount_of_b)
      ra = rgb(a)
      rb = rgb(b)
      to_hex(ra.zip(rb).map { |x, y| (x * (1 - amount_of_b)) + (y * amount_of_b) })
    end

    def shift(lch, delta_lightness)
      from_oklch((lch[0] + delta_lightness).clamp(0.0, 1.0), lch[1], lch[2])
    end

    def to_hex(values)
      "##{values.map { |v| v.round.clamp(0, 255).to_s(16).rjust(2, '0') }.join}"
    end

    def linear(c)
      c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055)**2.4
    end

    def gamma(c)
      c <= 0.0031308 ? 12.92 * c : (1.055 * (c**(1 / 2.4))) - 0.055
    end

    # hex -> [lightness 0..1, chroma, hue degrees]
    def to_oklch(hex)
      r, g, b = rgb(hex).map { |c| linear(c / 255.0) }
      l = Math.cbrt((0.4122214708 * r) + (0.5363325363 * g) + (0.0514459929 * b))
      m = Math.cbrt((0.2119034982 * r) + (0.6806995451 * g) + (0.1073969566 * b))
      s = Math.cbrt((0.0883024619 * r) + (0.2817188376 * g) + (0.6299787005 * b))
      ok_l = (0.2104542553 * l) + (0.7936177850 * m) - (0.0040720468 * s)
      ok_a = (1.9779984951 * l) - (2.4285922050 * m) + (0.4505937099 * s)
      ok_b = (0.0259040371 * l) + (0.7827717662 * m) - (0.8086757660 * s)
      chroma = Math.sqrt((ok_a**2) + (ok_b**2))
      hue = (Math.atan2(ok_b, ok_a) * 180 / Math::PI) % 360
      [ok_l, chroma, hue]
    end

    # [lightness, chroma, hue] -> hex, reducing chroma until the colour fits sRGB
    def from_oklch(lightness, chroma, hue)
      chroma = chroma.to_f
      30.times do
        values = oklch_rgb(lightness, chroma, hue)
        return to_hex(values.map { |v| gamma(v) * 255 }) if values.all? { |v| v >= -0.0005 && v <= 1.0005 }

        chroma *= 0.88
      end
      to_hex(oklch_rgb(lightness, 0, hue).map { |v| gamma(v.clamp(0.0, 1.0)) * 255 })
    end

    def oklch_rgb(lightness, chroma, hue)
      rad = hue * Math::PI / 180
      a = chroma * Math.cos(rad)
      b = chroma * Math.sin(rad)
      l = (lightness + (0.3963377774 * a) + (0.2158037573 * b))**3
      m = (lightness - (0.1055613458 * a) - (0.0638541728 * b))**3
      s = (lightness - (0.0894841775 * a) - (1.2914855480 * b))**3
      [
        (4.0767416621 * l) - (3.3077115913 * m) + (0.2309699292 * s),
        (-1.2684380046 * l) + (2.6097574011 * m) - (0.3413193965 * s),
        (-0.0041960863 * l) - (0.7034186147 * m) + (1.7076147010 * s)
      ].map { |v| v.clamp(-1.0, 2.0) }
    end
  end
end
