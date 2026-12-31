"""A store's favicon (the icon in the browser tab), drawn from the store's own colours.

    store_favicon("https://shop.tellora.store", letter="R")
    -> {"png": "<base64 PNG, 512x512>", "background": "#c6ff00", "text": "#111111",
        "font": "Bricolage Grotesque", "letter": "R", "source": "button"}

The colours are read from the store as a visitor sees it, not from settings: a store's button
colours come from different places depending on its design (its own design, an older AI design,
an uploaded or copied design, a colour the owner asked for), and the page shows the result of
all of them. So the store's products page is opened in a browser and the colours of its main
button are read: a visible main button when there is one, otherwise the page's button colours
(--button / --button-text). The letter is drawn in the store's heading font, centred on its
real outline, on a rounded square of the button colour.

colour: the owner's own favicon colour (hex), instead of the button colour; the letter is then
white or near-black, whichever reads on it.
"""
import base64
import logging

from playwright.sync_api import sync_playwright

from app.services.site_capture import LOAD_TIMEOUT, CaptureError, _fresh_context, _launch
from app.services.web_guard import is_public_url

logger = logging.getLogger(__name__)

SIZE = 512
PAGE = "/products"   # a page every store has, with the store's header, buttons and colours

# Reads the store's colours and heading font, and draws the favicon on a canvas
DRAW_JS = r"""async ([letter, own, size]) => {
  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = size;
  const ctx = canvas.getContext('2d');
  // any CSS colour -> #rrggbb, or null when it is see-through
  const hex = value => {
    if (!value) return null;
    const probe = document.createElement('span');
    probe.style.color = 'transparent';
    probe.style.color = String(value).trim();
    if (!probe.style.color) return null;
    document.body.appendChild(probe);
    const rgb = getComputedStyle(probe).color;
    probe.remove();
    const m = rgb.match(/rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:\s*[,/]\s*([\d.]+%?))?/);
    if (!m) return null;
    let alpha = m[4] === undefined ? 1 : parseFloat(m[4]) / (m[4].endsWith('%') ? 100 : 1);
    if (alpha < 0.9) return null;
    return '#' + [m[1], m[2], m[3]].map(v => Math.round(+v).toString(16).padStart(2, '0')).join('');
  };
  const lum = h => {
    const c = [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16) / 255).map(v => v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4));
    return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
  };
  const contrast = (a, b) => { const x = lum(a), y = lum(b); return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05); };
  const textOn = bg => contrast(bg, '#ffffff') >= contrast(bg, '#111111') ? '#ffffff' : '#111111';
  const seen = el => { const r = el.getBoundingClientRect(); const s = getComputedStyle(el);
    return r.width > 20 && r.height > 14 && s.visibility !== 'hidden' && s.display !== 'none' && parseFloat(s.opacity) > 0.5; };

  // the store's colours: its main button as shown, else the page's button colours
  let background = null, text = null, source = null;
  const button = [...document.querySelectorAll('.btn-primary, button.btn-primary, a.btn-primary, [class*="btn-primary"]')]
    .find(el => seen(el) && hex(getComputedStyle(el).backgroundColor));
  if (button) {
    background = hex(getComputedStyle(button).backgroundColor);
    text = hex(getComputedStyle(button).color);
    source = 'button';
  }
  if (!background) {
    const root = getComputedStyle(document.documentElement);
    background = hex(root.getPropertyValue('--button')) || hex(root.getPropertyValue('--primary'));
    text = hex(root.getPropertyValue('--button-text'));
    source = background ? 'theme' : null;
  }
  if (!background) {
    background = hex(getComputedStyle(document.body).color) || '#111111';
    text = hex(getComputedStyle(document.body).backgroundColor);
    source = 'page';
  }
  if (own) { background = hex(own) || background; text = null; source = 'owner'; }
  // the letter must read on it (a page's button text can be close to its colour)
  if (!text || contrast(background, text) < 3) text = textOn(background);

  // the heading font, as the store's headings show it
  let heading = null;
  for (const sel of ['h1', 'h2', '.font-heading', 'h3', 'header a']) {
    heading = [...document.querySelectorAll(sel)].find(seen);
    if (heading) break;
  }
  heading = heading || document.body;
  const family = getComputedStyle(heading).fontFamily || 'sans-serif';
  const weight = Math.max(600, parseInt(getComputedStyle(heading).fontWeight, 10) || 700);
  let fontSize = size * 0.66;
  const font = s => `${weight} ${s}px ${family}`;
  try { await document.fonts.load(font(fontSize), letter); await document.fonts.ready; } catch (e) {}

  // rounded square of the store's colour
  const r = size * 0.22;
  ctx.fillStyle = background;
  ctx.beginPath();
  if (ctx.roundRect) ctx.roundRect(0, 0, size, size, r);
  else { ctx.moveTo(r, 0); ctx.arcTo(size, 0, size, size, r); ctx.arcTo(size, size, 0, size, r); ctx.arcTo(0, size, 0, 0, r); ctx.arcTo(0, 0, size, 0, r); }
  ctx.fill();

  // the letter, centred on its real outline, at most 70% of the square
  ctx.font = font(fontSize);
  let m = ctx.measureText(letter);
  let w = m.actualBoundingBoxLeft + m.actualBoundingBoxRight, h = m.actualBoundingBoxAscent + m.actualBoundingBoxDescent;
  const fit = Math.min((size * 0.7) / Math.max(w, 1), (size * 0.62) / Math.max(h, 1), 1.4);
  fontSize *= fit;
  ctx.font = font(fontSize);
  m = ctx.measureText(letter);
  w = m.actualBoundingBoxLeft + m.actualBoundingBoxRight; h = m.actualBoundingBoxAscent + m.actualBoundingBoxDescent;
  ctx.fillStyle = text;
  ctx.textBaseline = 'alphabetic';
  ctx.textAlign = 'left';
  ctx.fillText(letter, (size - w) / 2 + m.actualBoundingBoxLeft, (size - h) / 2 + m.actualBoundingBoxAscent);

  const name = family.split(',')[0].replace(/["']/g, '').trim();
  return { png: canvas.toDataURL('image/png').split(',')[1], background, text, font: name, source };
}"""


def store_favicon(store_url: str, letter: str, colour: str = None, allow_local_port: int = None) -> dict:
    """The favicon of the store at store_url (see the top of this file)."""
    letter = (letter or "").strip()[:2] or "S"
    base = store_url.rstrip("/")
    if not base.startswith(("http://", "https://")):
        base = "https://" + base
    url = base + PAGE
    if allow_local_port is None and not is_public_url(url):
        raise CaptureError("That store address cannot be opened.")
    with sync_playwright() as p:
        browser = _launch(p)
        try:
            context = _fresh_context(browser, allow_local_port=allow_local_port, width=1280)
            page = context.new_page()
            response = page.goto(url, wait_until="load", timeout=LOAD_TIMEOUT)
            if response is not None and response.status >= 400:
                # an unusual store without the products page: its home page has the same colours
                response = page.goto(base + "/", wait_until="load", timeout=LOAD_TIMEOUT)
            page.wait_for_timeout(800)
            result = page.evaluate(DRAW_JS, [letter, colour, SIZE])
            context.close()
        finally:
            browser.close()
    png = base64.b64decode(result["png"])
    if not png.startswith(b"\x89PNG"):
        raise CaptureError("The favicon could not be drawn.")
    result["letter"] = letter
    logger.info(f"favicon of {base}: {letter} {result['text']} on {result['background']} ({result['source']}, {result['font']})")
    return result
