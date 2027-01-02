"""Copies a store's design from its live web address, as the browser shows it.

    capture_site("https://yourstore.com")  -> package (see below)

What it does, for the home page and one product and one collection page:
  1. Opens the page in Chromium (Playwright) at 1440 px, waits until it has loaded,
     and scrolls through it so lazy images load; then at 1280, 768 and 390 px so the
     images for those screen sizes load too.
  2. Keeps every CSS, font, image and video file exactly as the browser received it
     (byte for byte, nothing recompressed).
  3. Takes the page as the browser built it (after their scripts ran), removes the
     scripts, and points every file address at the saved copy.
  4. Pixel check: opens their live page and the copy side by side at 1440, 1280, 768
     and 390 px, compares the full-page screenshots pixel by pixel, and reports the
     match per page and width.
  5. Difference finder: compares the two pages section by section and names every
     section that is missing, extra or a different height in the copy, and every file the
     copy could not load. Missing files are fetched and the copy is checked again
     (up to FIX_ROUNDS times). Sliders, marquees and timers are marked "changes by itself".

The package has the same shape as design_package.build_package, so the store app
installs it like an uploaded design:
  { "source", "index": "index.html", "pages": {"home": "index.html", "product": ..., "collection": ...},
    "map": {}, "files": [{"path", "content_type", "data" (base64)}],
    "report": {"home": {"1440": {"match": 99.97, ...}, ...}, ...} }

Test it on its own (writes the package to a folder and prints the report):
    python -m app.services.site_capture https://yourstore.com /tmp/capture
"""
import base64
import html as html_lib
import hashlib
import http.server
import io
import json
import logging
import mimetypes
import os
import posixpath
import re
import shutil
import socketserver
import sys
import tempfile
import threading
import time
from functools import partial
from urllib.parse import urljoin, urlsplit, urlunsplit, unquote

import httpx
from PIL import Image, ImageChops
from playwright.sync_api import sync_playwright

from app.services.web_guard import UnsafeAddress, check_url, is_public_url

logger = logging.getLogger(__name__)

WIDTHS = [1440, 1280, 768, 390]            # screen widths the pixel check compares
# Screen widths the copy keeps an arrangement for, when the site arranges itself with scripts
# per width (Wix): the common computer, laptop, tablet and phone widths, so every screen gets
# the arrangement made for a width close to its own (not a 1440px one stretched or cut short)
VARIANT_WIDTHS = [2560, 1920, 1680, 1536, 1440, 1366, 1280, 1024, 768, 390]
PHONE_WIDTH = 390              # opened as a real phone (iPhone): sites such as Wix show phones a separate mobile site
PHONE_HEIGHT = 844
MOBILE_USER_AGENT = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 "
                     "(KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1")
VARIANT_STYLE_SHARE = 0.03     # share of differing inline styles between widths that needs one copy per width
VIEW_HEIGHT = 900
LOAD_TIMEOUT = 60_000          # ms, first load of a page
IDLE_TIMEOUT = 6_000           # ms, waiting for the network to go quiet (trackers never stop, so keep it short)
BAND = 100                     # px, height of the rows the report checks one by one
PREVIEW_WIDTHS = {1440: 960, 768: 768, 390: 390}  # screen width -> width of the preview picture
PREVIEW_MAX_HEIGHT = 16000     # px, longer pages are cut in the preview (the check still uses all of it)
MAX_FILE = 30 * 1024 * 1024    # bytes per file
MAX_TOTAL = 150 * 1024 * 1024  # bytes per store (the package travels as JSON)
MAX_FILES = 3000
DIFF_THRESHOLD = 24            # colour difference (0-255) that counts as a different pixel
FIX_ROUNDS = 2                 # times missing files are fetched and the copy is checked again
SIZE_TOLERANCE = 3             # px a section may differ in height before it is reported
MAX_PROBLEMS = 15              # per page and width
USER_AGENT = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
              "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")

KEEP_TYPES = {"stylesheet", "font", "image", "media"}
EXTENSIONS = {
    "text/css": ".css", "font/woff2": ".woff2", "font/woff": ".woff", "font/ttf": ".ttf",
    "font/otf": ".otf", "application/font-woff": ".woff", "application/font-woff2": ".woff2",
    "image/jpeg": ".jpg", "image/png": ".png", "image/webp": ".webp", "image/avif": ".avif",
    "image/gif": ".gif", "image/svg+xml": ".svg", "image/x-icon": ".ico", "image/vnd.microsoft.icon": ".ico",
    "video/mp4": ".mp4", "video/webm": ".webm",
}
CSS_URL = re.compile(r"""url\(\s*(['"]?)([^'")]+)\1\s*\)""", re.I)
CSS_IMPORT = re.compile(r"""@import\s+(?:url\()?\s*(['"])([^'"]+)\1""", re.I)

# Stops transitions, so both pages are photographed in the same state
FREEZE_CSS = ("*,*::before,*::after{transition:none!important;caret-color:transparent!important}"
              "html{scroll-behavior:auto!important}")
# Same moment on both pages: endless animations (marquees, tickers, spinners) are put at their
# start; one-time animations (fade-in / slide-in when a section scrolls into view, as on Wix)
# are put at their end, the way a visitor sees the page once it has appeared. (Putting those at
# their start too would hide the very sections being compared.)
FREEZE_JS = """() => {
  document.getAnimations().forEach(a => {
    try {
      const endless = a.effect && a.effect.getComputedTiming().iterations === Infinity;
      if (endless) { a.pause(); a.currentTime = 0; } else if (a.playState !== 'finished') { a.finish(); }
    } catch (e) {}
  });
  // Background videos: compared by their still picture on both pages. A video's frame depends
  // on the moment, and a site's script shows its still picture (Wix's poster) over a paused
  // video while the copy shows the video; so for the comparison the video is hidden and the
  // picture laid over it (or the video's own poster frame) is shown, on the live page and the
  // copy alike.
  document.querySelectorAll('video').forEach(v => {
    try {
      v.pause(); v.currentTime = 0;
      if (v.hasAttribute('controls')) return;
      const vr = v.getBoundingClientRect();
      const area = vr.width * vr.height;
      let picture = false;
      for (let s = v.nextElementSibling; s; s = s.nextElementSibling) {
        const r = s.getBoundingClientRect();
        const w = Math.min(r.right, vr.right) - Math.max(r.left, vr.left);
        const h = Math.min(r.bottom, vr.bottom) - Math.max(r.top, vr.top);
        const hasPicture = s.tagName === 'IMG' || s.querySelector('img') || getComputedStyle(s).backgroundImage !== 'none';
        if (area > 0 && w > 0 && h > 0 && w * h >= 0.8 * area && hasPicture) {
          s.style.setProperty('opacity', '1', 'important');
          s.style.setProperty('visibility', 'visible', 'important');
          s.style.setProperty('transition', 'none', 'important');
          picture = true;
        }
      }
      if (picture) {
        v.style.setProperty('opacity', '0', 'important');
      } else {
        v.style.setProperty('opacity', '1', 'important');
        v.style.setProperty('visibility', 'visible', 'important');
      }
      v.style.setProperty('transition', 'none', 'important');
    } catch (e) {}
  });
}"""

# Analytics, ads and chat trackers: they never change how the page looks, but keep the network
# busy so every wait runs to its timeout
TRACKERS = re.compile(
    r"(google-analytics\.com|googletagmanager\.com|doubleclick\.net|googleadservices\.com|"
    r"facebook\.(net|com)/(tr|signals)|connect\.facebook\.net|hotjar\.(com|io)|clarity\.ms|"
    r"/\.well-known/shopify/monorail|monorail-edge\.shopifysvc\.com|/api/collect|/web-pixels|"
    r"analytics\.tiktok\.com|snap\.licdn\.com|bat\.bing\.com|cdn\.mxpnl\.com)", re.I)
# "Load more" / endless scroll: the next page of products, fetched by script while scrolling.
# The copy keeps the first page only; the store shows its own pages of products.
NEXT_PAGE = re.compile(r"[?&]page=([2-9]|\d\d+)\b")

# A site that will not show itself to the copier: bot protection (Akamai, Cloudflare, Imperva,
# DataDome...), a captcha, or a password page. The copy would be a copy of that page, so the
# copy stops with a clear message instead.
BLOCK_STATUSES = {401, 403, 429, 503}
BLOCK_WORDS = re.compile(
    r"(access denied|you don.?t have permission to access|attention required|just a moment|"
    r"checking (if the site connection is secure|your browser)|verify(ing)? (that )?you are (a )?human|"
    r"are you a (robot|human)|request unsuccessful|incapsula incident|pardon our interruption|"
    r"errors\.edgesuite\.net|enable javascript and cookies to continue|captcha|bot protection|"
    r"ddos protection|request blocked|you have been blocked|this request was blocked)", re.I)
BLOCK_MAX_TEXT = 2500          # characters: a real store page says much more than a block page
CHALLENGE_WAIT = 8_000         # ms: some checks ("Just a moment...") pass by themselves in a real browser
PAGE_STATE_JS = """() => ({
  title: document.title || '',
  text: (document.body ? document.body.innerText : '').replace(/\\s+/g, ' ').trim().slice(0, 3000),
  password: !!document.querySelector('form[action*="/password"], input[name="password"][type="password"]')
                && /password/i.test(location.pathname + ' ' + document.title)
})"""

SCROLL_JS = """async () => {
  const step = Math.max(300, Math.floor(window.innerHeight * 0.8));
  let last = -1;
  for (let i = 0; i < 80; i++) {
    window.scrollBy(0, step);
    await new Promise(r => setTimeout(r, 180));
    const y = window.scrollY;
    if (y === last) break;
    last = y;
  }
  window.scrollTo(0, 0);
  await new Promise(r => setTimeout(r, 300));
}"""

# Finds one product page and one collection page linked from the home page (same site)
LINKS_JS = """() => {
  const here = location.origin;
  const links = [...document.querySelectorAll('a[href]')].map(a => a.href).filter(h => h.startsWith(here));
  const pick = patterns => links.find(h => patterns.some(p => new URL(h).pathname.includes(p)));
  return {
    product: pick(['/products/', '/product/']) || null,
    collection: pick(['/collections/', '/product-category/', '/category/', '/shop/']) || null
  };
}"""

# Turns the live page into a static copy: removes scripts, points file addresses at the saved copies
REWRITE_JS = """(map) => {
  // One-time animations (a section fading or sliding in when scrolled into view) are run to
  // their end and their end state is written onto the element, so the copy shows the section
  // as visitors see it, not half-way or still hidden (the copy has no scripts to run them)
  // A CSS animation would play again when the copy opens (a theme's fade-in stays on the
  // element's class), so it is switched off on the element, which keeps its end state.
  const all = document.getAnimations();
  const moving = new Set(all.filter(a => { try { return a.effect && a.effect.getComputedTiming().iterations === Infinity; } catch (e) { return false; } })
                            .map(a => a.effect && a.effect.target));
  all.forEach(a => {
    try {
      const endless = a.effect && a.effect.getComputedTiming().iterations === Infinity;
      if (endless) return;
      if (a.playState !== 'finished') a.finish();
      const target = a.effect && a.effect.target;
      if (target && a.commitStyles) { a.commitStyles(); a.cancel(); }
      if (target && target.style && !a.effect.pseudoElement && a instanceof CSSAnimation && !moving.has(target)) {
        target.style.setProperty('animation', 'none', 'important');
      }
    } catch (e) {}
  });
  // A copied file -> its copy; any other file -> its full address, so it means the same
  // file as on the live page wherever the copy is opened from
  const local = (value) => {
    if (!value || /^(data:|blob:|#|about:|javascript:)/i.test(value.trim())) return null;
    try {
      const u = new URL(value, document.baseURI);
      if (!/^https?:$/.test(u.protocol)) return null;
      const key = u.href.split('#')[0];
      return map[key] ? map[key] + (u.hash || '') : u.href;
    } catch (e) { return null; }
  };
  const swapCss = (css, base) => css.replace(/url\\(\\s*(['"]?)([^'")]+)\\1\\s*\\)/gi, (m, q, ref) => {
    if (/^(data:|#)/i.test(ref)) return m;
    let u; try { u = new URL(ref, base); } catch (e) { return m; }
    if (!/^https?:$/.test(u.protocol)) return m;
    const abs = u.href.split('#')[0];
    return `url(${q}${map[abs] || u.href}${q})`;
  });
  // srcset: "address size, address size". An address can itself hold commas (Wix:
  // .../v1/fill/w_294,h_294,al_c/file.jpg), so it is read up to the next space, as browsers do
  const swapSrcset = (value) => {
    const out = [];
    let i = 0;
    while (i < value.length) {
      while (i < value.length && /[\\s,]/.test(value[i])) i++;
      if (i >= value.length) break;
      let j = i;
      while (j < value.length && !/\\s/.test(value[j])) j++;
      let url = value.slice(i, j), size = '';
      if (/,$/.test(url)) {
        url = url.replace(/,+$/, '');
      } else {
        let k = j;
        while (k < value.length && value[k] !== ',') k++;
        size = value.slice(j, k).trim();
        j = k + 1;
      }
      i = j;
      out.push((local(url) || url) + (size ? ' ' + size : ''));
    }
    return out.join(', ');
  };

  // Videos: a site's own script often starts its background videos (Wix, sliders), and hides
  // them (showing a still picture) while they are paused, e.g. when scrolled out of view. The
  // copy has no scripts, so a video without player controls always plays by itself (muted,
  // looping, as background videos do) and is always shown; a video whose address was set by
  // script gets it as an attribute
  document.querySelectorAll('video').forEach(v => {
    if (!v.getAttribute('src') && !v.querySelector('source[src]') && /^https?:/i.test(v.currentSrc || '')) {
      v.setAttribute('src', v.currentSrc);
    }
    if (!v.hasAttribute('controls')) {
      ['autoplay', 'muted', 'loop', 'playsinline'].forEach(a => v.setAttribute(a, ''));
      v.setAttribute('preload', 'auto');
      v.style.setProperty('opacity', '1', 'important');
      v.style.setProperty('visibility', 'visible', 'important');
      // A still picture laid over the video (Wix's "bgVideoposter"), which the site's script
      // hides once the video plays: hidden in the copy too, and kept as the video's poster so
      // the picture still shows while the video loads
      const vr = v.getBoundingClientRect();
      const area = vr.width * vr.height;
      const covers = el => {
        const r = el.getBoundingClientRect();
        const w = Math.min(r.right, vr.right) - Math.max(r.left, vr.left);
        const h = Math.min(r.bottom, vr.bottom) - Math.max(r.top, vr.top);
        return area > 0 && w > 0 && h > 0 && w * h >= 0.8 * area;
      };
      for (let s = v.nextElementSibling; s; s = s.nextElementSibling) {
        const pic = s.tagName === 'IMG' ? s : s.querySelector('img');
        const background = getComputedStyle(s).backgroundImage !== 'none';
        if (!(pic || background) || !covers(s)) continue;
        if (pic && !v.getAttribute('poster') && /^https?:/i.test(pic.currentSrc || pic.src || '')) {
          v.setAttribute('poster', pic.currentSrc || pic.src);
        }
        s.style.setProperty('opacity', '0', 'important');
      }
    }
  });

  const bare = h => h.replace(/^www[.]/, '');
  document.querySelectorAll('a[href], area[href], form[action]').forEach(el => {
    const name = el.tagName === 'FORM' ? 'action' : 'href';
    try {
      const u = new URL(el.getAttribute(name), document.baseURI);
      if (/^https?:$/.test(u.protocol) && bare(u.hostname) === bare(location.hostname)) {
        el.setAttribute(name, u.pathname + u.search + u.hash);
      }
    } catch (e) {}
  });
  document.querySelectorAll('script').forEach(s => { if (s.type !== 'application/ld+json') s.remove(); });
  document.querySelectorAll('link[rel="modulepreload"], link[rel="preload"][as="script"], link[rel="prefetch"], link[rel="dns-prefetch"], link[rel="preconnect"], base').forEach(l => l.remove());
  document.querySelectorAll('*').forEach(el => {
    for (const attr of [...el.attributes]) {
      if (/^on/i.test(attr.name)) el.removeAttribute(attr.name);
    }
    for (const name of ['src', 'poster', 'data-src', 'data-bg', 'data-background']) {
      const repl = local(el.getAttribute(name)); if (repl) el.setAttribute(name, repl);
    }
    if (el.tagName === 'LINK') { const repl = local(el.getAttribute('href')); if (repl) el.setAttribute('href', repl); }
    for (const name of ['srcset', 'data-srcset', 'imagesrcset']) {
      const v = el.getAttribute(name); if (v) el.setAttribute(name, swapSrcset(v));
    }
    const style = el.getAttribute('style');
    if (style && /url\\(/i.test(style)) el.setAttribute('style', swapCss(style, document.baseURI));
  });
  document.querySelectorAll('style').forEach(s => { s.textContent = swapCss(s.textContent, document.baseURI); });
  return '<!DOCTYPE html>\\n' + document.documentElement.outerHTML;
}"""


# Every section of the page (wide or near the top of the tree): where it is and how tall,
# keyed by its place in the page so the same section is found in the live page and the copy
BLOCKS_JS = r"""() => {
  const skip = new Set(['SCRIPT', 'NOSCRIPT', 'LINK', 'STYLE', 'META', 'TEMPLATE', 'BR', 'svg', 'PATH']);
  const dynamic = /slide|carousel|swiper|slick|splide|flickity|glide|marquee|ticker|countdown|timer|announcement|rotat|scrolling-text|testimonial/i;
  const vw = window.innerWidth;
  const out = [];
  const nameOf = el => {
    let n = el.tagName.toLowerCase();
    if (el.id) n += '#' + el.id;
    const cls = typeof el.className === 'string' ? el.className.trim().split(/\s+/).filter(Boolean).slice(0, 2) : [];
    if (cls.length) n += '.' + cls.join('.');
    return n.slice(0, 90);
  };
  const state = /active|visible|loaded|loading|open|show|hidden|animat|current|selected|initialized|^is-|^js-|^aos/i;
  const signature = el => {
    const cls = typeof el.className === 'string'
      ? el.className.trim().split(/\s+/).filter(c => c && !state.test(c))[0] : '';
    return el.tagName.toLowerCase() + (el.id && !/\d{4,}/.test(el.id) ? '#' + el.id : (cls ? '.' + cls : ''));
  };
  const walk = (el, path, depth, inDynamic) => {
    const counts = {};
    for (const c of el.children) {
      if (skip.has(c.tagName)) continue;
      const sig = signature(c);
      counts[sig] = (counts[sig] || 0) + 1;
      const key = path + '>' + sig + ':' + counts[sig];
      const r = c.getBoundingClientRect();
      const cs = getComputedStyle(c);
      const visible = r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden' && cs.opacity !== '0';
      const cls = typeof c.className === 'string' ? c.className : '';
      const dyn = inDynamic || dynamic.test(cls) || dynamic.test(c.id || '');
      if (depth <= 3 || (r.width >= vw * 0.4 && r.height >= 24)) {
        out.push({ k: key, n: nameOf(c), y: Math.round(r.top + window.scrollY), h: Math.round(r.height), v: visible,
                   x: Math.round(r.left + window.scrollX), w: Math.round(r.width),
                   t: (c.innerText || '').trim().replace(/\s+/g, ' ').slice(0, 60), dyn: dyn });
        if (depth < 12 && out.length < 2500) walk(c, key, depth + 1, dyn);
      }
    }
  };
  // a copy holding one arrangement per screen width: the one shown stands for the page
  const shown = [...document.body.children].find(c => c.classList && c.classList.contains('tl-w')
                                                   && getComputedStyle(c).display !== 'none');
  walk(shown || document.body, 'body', 0, false);
  const broken = [...document.images].filter(i => i.complete && i.naturalWidth === 0 && (i.currentSrc || i.src))
                                     .map(i => i.currentSrc || i.src).slice(0, 50);
  return { blocks: out, broken: broken };
}"""


# The page's videos that can be seen: where they play from and whether they are playing AND
# can be seen (not see-through, not hidden, not covered by a picture on top), so a video that
# plays behind a still picture counts as not playing
VIDEOS_JS = """async () => {
  const out = [];
  for (const v of document.querySelectorAll('video')) {
    const r0 = v.getBoundingClientRect();
    if (!(r0.width > 0 && r0.height > 0) || getComputedStyle(v).display === 'none') continue;
    // seen: not see-through or hidden, itself or any parent
    const seen = el => {
      for (; el && el.nodeType === 1; el = el.parentElement) {
        const cs = getComputedStyle(el);
        if (parseFloat(cs.opacity) < 0.05 || cs.visibility === 'hidden') return false;
      }
      return true;
    };
    let shown = seen(v);
    if (shown) {
      v.scrollIntoView({ block: 'center' });
      await new Promise(res => setTimeout(res, 150));
      const r = v.getBoundingClientRect();
      // the first thing that can be seen at the video's middle must be the video
      const stack = document.elementsFromPoint(r.left + r.width / 2, Math.max(0, r.top) + Math.min(r.height, innerHeight) / 2);
      const top = stack.find(el => seen(el));
      shown = !!top && (top === v || v.contains(top) || top.contains(v));
    }
    out.push({ src: (v.currentSrc || v.getAttribute('src') || '').slice(0, 200),
               playing: !v.paused && v.readyState >= 2 && shown });
  }
  window.scrollTo(0, 0);
  await new Promise(res => setTimeout(res, 200));
  return out;
}"""


class CaptureError(Exception):
    pass


def _blocked_reason(status: int, state: dict):
    """Why the page is not the store itself (bot protection, captcha, password page), or None."""
    text = state.get("text") or ""
    words = BLOCK_WORDS.search(state.get("title") or "") or (len(text) <= BLOCK_MAX_TEXT and BLOCK_WORDS.search(text))
    if state.get("password"):
        return "password"
    if status in BLOCK_STATUSES or words:
        return (words.group(0).strip().capitalize() if words else f"error {status}")
    return None


def _check_not_blocked(page, url: str, status: int):
    """Stops the copy when the site answered with a block page instead of the store."""
    reason = _blocked_reason(status, page.evaluate(PAGE_STATE_JS))
    if reason and reason != "password":
        page.wait_for_timeout(CHALLENGE_WAIT)  # a browser check may let us through by itself
        status = 200 if page.url != url else status
        reason = _blocked_reason(status, page.evaluate(PAGE_STATE_JS))
    if not reason:
        return
    host = urlsplit(url).hostname or url
    if reason == "password":
        raise CaptureError(f"{host} is protected with a password, so we cannot see it. Remove the password "
                           "for a moment and copy again, or use screenshots instead.")
    raise CaptureError(f"{host} blocked our copier: its bot protection answered \"{reason}\" instead of "
                       "showing the store. Ask your website host to allow it for a moment and copy again, "
                       "or use screenshots instead.")


# ---- files ---------------------------------------------------------------------

def _local_path(url: str, content_type: str) -> str:
    """Where a file is saved: assets/<host>/<path>, with a short hash when the address has a query."""
    parts = urlsplit(url)
    path = unquote(parts.path or "/")
    if path.endswith("/"):
        path += "index"
    path = posixpath.normpath("/" + path).lstrip("/")
    path = re.sub(r"[^A-Za-z0-9._/\-]", "_", path)[:180] or "file"
    base, ext = posixpath.splitext(path)
    known = EXTENSIONS.get(content_type.split(";")[0].strip().lower())
    if not ext or (known and ext.lower() not in (known, ".jpeg", ".woff", ".woff2")):
        ext = known or ext or ".bin"
    if parts.query:
        base += "__" + hashlib.sha1(parts.query.encode()).hexdigest()[:10]
    host = re.sub(r"[^A-Za-z0-9.\-]", "_", parts.hostname or "site")
    return f"assets/{host}/{base}{ext}"


class Files:
    """The files of the copy, keyed by their original address."""

    def __init__(self):
        self.by_url = {}   # url -> {"path", "content_type", "data"}
        self.total = 0
        self.partial = set()  # videos the browser loaded in pieces (206): fetched whole later

    def add(self, url: str, content_type: str, data: bytes):
        url = url.split("#")[0]
        if url in self.by_url or not data or len(data) > MAX_FILE:
            return
        if self.total + len(data) > MAX_TOTAL or len(self.by_url) >= MAX_FILES:
            return
        self.by_url[url] = {"path": _local_path(url, content_type or ""), "content_type": content_type or "", "data": data}
        self.total += len(data)

    def path_map(self) -> dict:
        return {url: f["path"] for url, f in self.by_url.items()}


def _is_css(entry: dict, url: str) -> bool:
    return "text/css" in entry["content_type"] or urlsplit(url).path.lower().endswith(".css")


def _fetch(client: httpx.Client, url: str):
    if not is_public_url(url):
        return None
    try:
        r = client.get(url)
        if r.status_code == 200 and len(r.content) <= MAX_FILE:
            return r.headers.get("content-type", ""), r.content
    except httpx.HTTPError:
        pass
    return None


def _fetch_partial(files: Files):
    """Videos the browser only loaded in pieces (range requests, 206): fetched whole, so the
    copy has the full file. One that is too large keeps playing from its own address."""
    with httpx.Client(headers={"User-Agent": USER_AGENT}, timeout=120, follow_redirects=True) as client:
        for url in sorted(files.partial - set(files.by_url))[:20]:
            fetched = _fetch(client, url)
            if fetched:
                files.add(url, fetched[0], fetched[1])


def _complete_css(files: Files):
    """Fetches what the CSS files refer to but the browser did not load (other screen sizes,
    hover images, imported CSS), then points the CSS at the saved copies."""
    with httpx.Client(headers={"User-Agent": USER_AGENT}, timeout=20, follow_redirects=True) as client:
        for _round in range(3):  # @import chains
            missing = set()
            for url, entry in list(files.by_url.items()):
                if not _is_css(entry, url):
                    continue
                css = entry["data"].decode("utf-8", "replace")
                for match in list(CSS_URL.finditer(css)) + list(CSS_IMPORT.finditer(css)):
                    ref = match.group(2).strip()
                    if ref.startswith(("data:", "#")):
                        continue
                    absolute = urljoin(url, ref).split("#")[0]
                    if absolute not in files.by_url:
                        missing.add(absolute)
            if not missing:
                break
            for absolute in list(missing)[:400]:
                fetched = _fetch(client, absolute)
                if fetched:
                    files.add(absolute, fetched[0], fetched[1])

    mapping = files.path_map()
    for url, entry in files.by_url.items():
        if not _is_css(entry, url):
            continue
        own_dir = posixpath.dirname(entry["path"])

        def swap(match, url=url, own_dir=own_dir):
            quote, ref = match.group(1), match.group(2).strip()
            if ref.startswith(("data:", "#")):
                return match.group(0)
            absolute, _, fragment = urljoin(url, ref).partition("#")
            target = mapping.get(absolute)
            if not target:
                return match.group(0)
            rel = posixpath.relpath(target, own_dir) + (f"#{fragment}" if fragment else "")
            return match.group(0).replace(match.group(2), rel)

        css = entry["data"].decode("utf-8", "replace")
        css = CSS_URL.sub(swap, css)
        css = CSS_IMPORT.sub(swap, css)
        entry["data"] = css.encode("utf-8")


# ---- browser -------------------------------------------------------------------

def _guard_routes(context, allow_local_port=None):
    """Blocks requests to private addresses (and to scripts' trackers we never need)."""
    def handle(route):
        url = route.request.url
        parts = urlsplit(url)
        if url.startswith(("data:", "blob:")):
            return route.continue_()
        if allow_local_port and parts.hostname == "127.0.0.1" and parts.port == allow_local_port:
            return route.continue_()
        if not is_public_url(url) or TRACKERS.search(url):
            return route.abort()
        if route.request.resource_type in ("fetch", "xhr") and NEXT_PAGE.search(url):
            return route.abort()
        return route.continue_()
    context.route("**/*", handle)


def _fresh_context(browser, allow_local_port=None, width=None):
    """A new, empty browser session for every page: no cookies or saved data from an earlier
    page. (Stores remember what was viewed, e.g. a "Recently viewed" section, and would show
    it on the next page.) The phone width is a real phone: phone browser name, touch, and the
    page's viewport setting obeyed, so the site shows what phones see."""
    if width == PHONE_WIDTH:
        context = browser.new_context(viewport={"width": PHONE_WIDTH, "height": PHONE_HEIGHT},
                                      user_agent=MOBILE_USER_AGENT, device_scale_factor=1, is_mobile=True,
                                      has_touch=True, locale="en-US", service_workers="block")
    else:
        context = browser.new_context(viewport={"width": width or WIDTHS[0], "height": VIEW_HEIGHT},
                                      user_agent=USER_AGENT, device_scale_factor=1, locale="en-US",
                                      service_workers="block")
    _guard_routes(context, allow_local_port=allow_local_port)
    return context


def _settle(page):
    try:
        page.wait_for_load_state("networkidle", timeout=IDLE_TIMEOUT)
    except Exception:
        pass
    page.evaluate(SCROLL_JS)
    try:
        page.wait_for_load_state("networkidle", timeout=IDLE_TIMEOUT)
    except Exception:
        pass


def _capture_page(browser, url: str, files: Files, phone: bool = False) -> dict:
    """Keeps the page's files; returns links to a product and a collection page, and the site's title.
    phone: opened as a phone, for the files only a phone gets (a separate mobile site)."""
    context = _fresh_context(browser, width=PHONE_WIDTH if phone else None)
    try:
        return _capture_in(context, url, files, phone=phone)
    finally:
        context.close()


def _capture_in(context, url: str, files: Files, phone: bool = False) -> dict:
    page = context.new_page()

    def keep(response):
        try:
            kind = response.request.resource_type
            if kind == "media" and response.status == 206:  # a video loaded in pieces
                files.partial.add(response.url.split("#")[0])
                return
            if kind not in KEEP_TYPES or response.status != 200:
                return
            files.add(response.url, response.headers.get("content-type", ""), response.body())
        except Exception:
            pass

    page.on("response", keep)
    try:
        response = page.goto(url, wait_until="load", timeout=LOAD_TIMEOUT)
    except Exception as e:
        page.close()
        raise CaptureError(f"The page {url} did not load ({type(e).__name__})") from e
    try:
        _check_not_blocked(page, url, response.status if response else 0)
    except CaptureError:
        page.close()
        raise

    _settle(page)
    if not phone:
        # images used at the other screen sizes
        for width in [w for w in VARIANT_WIDTHS if w not in (WIDTHS[0], PHONE_WIDTH)]:
            page.set_viewport_size({"width": width, "height": VIEW_HEIGHT})
            _settle(page)
        page.set_viewport_size({"width": WIDTHS[0], "height": VIEW_HEIGHT})
        _settle(page)

    links = page.evaluate(LINKS_JS)
    links["site"] = page.evaluate("""() => ({
      title: (document.querySelector('meta[property="og:site_name"]') || {}).content || document.title || '',
      description: (document.querySelector('meta[name="description"]') || document.querySelector('meta[property="og:description"]') || {}).content || ''
    })""")
    page.close()
    return links


# How the page is arranged at this width, leaving out the parts that move by themselves
# (sliders, scrolling bars, carousels, countdowns: their positions change with the width and the
# moment, on any site): the inline sizes / positions and how many elements there are. Two widths
# with the same fingerprint are arranged by CSS alone, so one copy serves both.
FINGERPRINT_JS = r"""() => {
  const moving = /slide|carousel|swiper|slick|splide|flickity|glide|marquee|ticker|countdown|timer|announcement|rotat|scrolling|testimonial|scroller/i;
  const seen = new Map();
  const inMoving = el => {
    const path = [];
    let found = false;
    for (let e = el; e && e !== document.body && !(e.classList && e.classList.contains('tl-w')); e = e.parentElement) {
      if (seen.has(e)) { found = seen.get(e); break; }
      path.push(e);
      const name = e.tagName + ' ' + (typeof e.className === 'string' ? e.className : '') + ' ' + (e.id || '');
      if (moving.test(name)) { found = true; break; }
    }
    path.forEach(e => seen.set(e, found));
    return found;
  };
  const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'LINK', 'META']);
  const els = [...document.body.querySelectorAll('*')].filter(e => !skip.has(e.tagName) && !inMoving(e));
  return { tags: els.length, styles: els.map(e => e.getAttribute('style') || '').filter(Boolean) };
}"""


# ---- sizes a site's script sets for the screen width ------------------------------------
#
# Some parts get their size from the site's script, for the screen it is opened on: an
# Instagram feed makes its photo tiles square (height = width), a theme makes the boxes of a row
# equally tall. The copy has no scripts, so it would keep the sizes of the width it was copied
# at on every screen. So the live page is resized through the common screen widths and the
# sizes its script writes (inline height / min-height / max-height) are recorded:
#   the same shape at every width (height = width x a fixed ratio)  -> aspect-ratio in the copy
#   other changes (equal-height boxes...)   -> the live size of each width, by media query
# The page must come back to exactly its sizes at its own width; if it does not, nothing is changed.

SIZE_WAIT = 1000       # ms for a site's script to set its sizes after a resize
SIZE_MAX = 3000        # sized parts followed at most

SIZES_JS = r"""(mode) => {
  const STORE = '[data-tl-menu-store]';
  const PROPS = ['height', 'min-height', 'max-height'];
  const px = v => /^-?[\d.]+px$/.test((v || '').trim()) ? parseFloat(v) : null;
  if (mode === 'mark') {
    let n = 0;
    for (const el of document.querySelectorAll('body [style]')) {
      if (n >= SIZE_MAX || el.closest(STORE)) continue;
      if (PROPS.some(p => px(el.style.getPropertyValue(p)) !== null)) el.setAttribute('data-tl-h', String(++n));
    }
    return n;
  }
  if (mode === 'clear') { document.querySelectorAll('[data-tl-h]').forEach(el => el.removeAttribute('data-tl-h')); return true; }
  const out = {};
  document.querySelectorAll('[data-tl-h]').forEach(el => {
    if (el.closest(STORE)) return;
    const v = {};
    PROPS.forEach(p => { v[p] = px(el.style.getPropertyValue(p)); });
    out[el.getAttribute('data-tl-h')] = { v, w: el.getBoundingClientRect().width };
  });
  return out;
}""".replace("SIZE_MAX", str(SIZE_MAX))

KEEP_SHAPE_JS = r"""(plan) => {
  Object.entries(plan.ratio).forEach(([id, wh]) => {
    const el = document.querySelector('[data-tl-h="' + id + '"]');
    if (!el) return;
    el.style.removeProperty('height');
    el.style.setProperty('aspect-ratio', wh[0] + ' / ' + wh[1]);
  });
  document.querySelectorAll('[data-tl-h]').forEach(el => { if (!plan.keep.includes(el.getAttribute('data-tl-h'))) el.removeAttribute('data-tl-h'); });
  return true;
}"""


def _script_sizes(page, width: int) -> str:
    """Follows the sizes the page's script sets at each screen width (see above). Sizes with a
    fixed shape get aspect-ratio in the page; returns the CSS with each width's sizes for the
    others ("" when there are none, or the page did not come back as it was)."""
    if not page.evaluate(SIZES_JS, "mark"):
        return ""
    seen = {width: page.evaluate(SIZES_JS, "read")}
    for other in [w for w in VARIANT_WIDTHS if w != width]:
        page.set_viewport_size({"width": other, "height": VIEW_HEIGHT})
        page.wait_for_timeout(SIZE_WAIT)
        seen[other] = page.evaluate(SIZES_JS, "read")
    page.set_viewport_size({"width": width, "height": VIEW_HEIGHT})
    page.wait_for_timeout(SIZE_WAIT + 300)
    page.evaluate("() => window.scrollTo(0, 0)")
    back = page.evaluate(SIZES_JS, "read")
    base = seen[width]

    def same(a, b):
        return a is not None and b is not None and all(
            (a["v"][p] is None and b["v"][p] is None) or (a["v"][p] is not None and b["v"][p] is not None and abs(a["v"][p] - b["v"][p]) < 1)
            for p in a["v"])
    if sum(1 for k in base if same(base[k], back.get(k))) < 0.98 * len(base):
        logger.warning(f"sizes at {width}px did not come back after resizing, left as they are")
        page.evaluate(SIZES_JS, "clear")
        return ""

    ratio, by_width = {}, {w: [] for w in seen}
    for key, first in base.items():
        for prop, value in first["v"].items():
            if value is None:
                continue
            series = {w: seen[w].get(key) for w in seen}
            if any(x is None or x["v"][prop] is None for x in series.values()):
                continue  # gone or no longer sized by the script at some width: left as it is
            values = {w: x["v"][prop] for w, x in series.items()}
            if max(values.values()) - min(values.values()) < 1:
                continue  # the same at every width
            widths_seen = [x["w"] for x in series.values()]
            if prop == "height" and min(widths_seen) > 0 and max(widths_seen) - min(widths_seen) > 5:
                shapes = [values[w] / series[w]["w"] for w in values]
                if max(shapes) - min(shapes) <= 0.01 * max(shapes):
                    ratio[key] = [round(first["w"], 2), round(value, 2)]
                    continue
            for w, v in values.items():
                by_width[w].append((key, prop, v))
    keep = sorted({key for rules in by_width.values() for key, _, _ in rules})
    page.evaluate(KEEP_SHAPE_JS, {"ratio": ratio, "keep": keep})
    if not keep:
        css = ""
    else:
        conditions = _width_conditions(list(seen))
        blocks = []
        for w, rules in sorted(by_width.items(), reverse=True):
            body = "".join(f'[data-tl-h="{key}"]{{{prop}:{v:.2f}px!important}}' for key, prop, v in rules)
            if body:
                blocks.append(f"@media {conditions[w]}{{{body}}}" if conditions[w] else body)
        css = "\n".join(blocks)
    logger.info(f"sizes set by the site's script: {len(ratio)} kept in shape, {len(keep)} per width")
    return css


# ---- sliders: on their first slide ---------------------------------------------------------
#
# A slider moves on by itself, so the copy would show whichever slide was up when it was copied.
# Visitors first see the first slide: the common slider scripts are asked to show it and stop.

FIRST_SLIDE_JS = r"""() => {
  let n = 0;
  const $ = window.jQuery;
  const each = (selector, fn) => { try { document.querySelectorAll(selector).forEach(el => { try { if (fn(el)) n++; } catch (e) {} }); } catch (e) {} };
  // Slider Revolution
  if ($ && $.fn && $.fn.revshowslide) each('rs-module, .rev_slider', el => { const s = $(el); s.revpause(); s.revshowslide(1); return true; });
  // Swiper
  each('.swiper, .swiper-container', el => { const s = el.swiper; if (!s) return false; if (s.autoplay && s.autoplay.stop) s.autoplay.stop(); if (s.slideToLoop) s.slideToLoop(0, 0); else s.slideTo(0, 0); return true; });
  // Slick, Owl Carousel (jQuery)
  if ($ && $.fn && $.fn.slick) each('.slick-initialized', el => { $(el).slick('slickPause'); $(el).slick('slickGoTo', 0, true); return true; });
  if ($ && $.fn && $.fn.owlCarousel) each('.owl-carousel.owl-loaded', el => { $(el).trigger('stop.owl.autoplay'); $(el).trigger('to.owl.carousel', [0, 0]); return true; });
  // Flickity
  if (window.Flickity && window.Flickity.data) each('.flickity-enabled', el => { const f = window.Flickity.data(el); if (!f) return false; f.stopPlayer && f.stopPlayer(); f.select(0, false, true); return true; });
  return n;
}"""


def _first_slides(page) -> int:
    try:
        count = page.evaluate(FIRST_SLIDE_JS)
    except Exception:
        return 0
    if count:
        page.wait_for_timeout(2000)  # the slide change animates
    return count


# ---- menus that open (sub-menus, the phone menu) ---------------------------------------
#
# A menu that opens on pointing or clicking is often built by the site's scripts only when it
# opens (Next.js / React sites), and the copy has no scripts. So while copying, each menu of the
# page's header is opened (pointed at on computers; clicked if that opens nothing; tapped on
# phones, the phone menu (☰) included, and one level of menus inside an open menu), and what
# opening it changed is kept: the attributes it changed (class, style, aria-expanded...) and
# the parts it added (kept hidden in the page). A small script of the copy's own (MENU_RUNTIME,
# not the site's) makes the same changes when a visitor points at, clicks or taps the menu.
# Menus that open by CSS alone need nothing: the copy keeps the site's CSS.
#
# The page must be exactly as it was after the menus are closed again; if it is not, it is
# loaded again and copied without them.

MENU_WAIT = 450        # ms for a menu to open or close
MENU_TIME = 45         # seconds for the menus of one screen width
MENU_TRIES = 4         # loads of the page when pressing a button changed it (that button skipped next time)
MENU_NARROW = [768, PHONE_WIDTH]  # also opened on the computer copy's page at these widths (one copy for all screens)

EXPLORE_JS = r"""() => {
  if (window.__tl) return true;
  const MOVING = /slide|carousel|swiper|slick|splide|flickity|glide|marquee|ticker|countdown|timer|rotat|scroller/i;
  const SKIP = /search|cart|bag\b|basket|checkout|account|log-?in|sign.?in|sign.?up|register|wish|favou?rite|close|dismiss|currency|country|region|language|locale|\blang\b|newsletter|subscribe|cookie|consent|chat|whatsapp|instagram|facebook|twitter|tiktok|youtube|pinterest|linkedin|share|play|pause|mute|video|slide|next|prev|arrow|scroll|dot|pagination/i;
  const MENU = /menu|nav|burger|hamburger|toggle|drawer|dropdown|more|categor|shop|collection|product|expand|submenu|sub-menu|accordion|disclosure/i;
  // language switches (a page in another language, Google Translate's widget): never pressed
  const LANGS = /^(english|eng?|עברית|עב|he|heb|ivrit|español|espanol|es|français|francais|fr|deutsch|de|italiano|it|português|portugues|pt|русский|ru|українська|uk|العربية|عربي|ar|हिन्दी|हिंदी|hi|中文|简体中文|繁體中文|zh|日本語|ja|한국어|ko|polski|pl|nederlands|nl|türkçe|tr|ελληνικά|el|svenska|dansk|norsk|suomi|čeština|magyar|română|ไทย|tiếng việt|bahasa|فارسی|اردو)$/i;
  const TRANSLATE = /translat|goog-te|gtranslate|weglot|lang-switch|language|locale|\blang\b|hreflang/i;
  const CLOSE = /close|dismiss|\u00d7|\u2715|\u2716|\u2573/i;
  const STORE = '[data-tl-menu-store]';
  let counter = 0, prefix = 'm';
  const byT = id => [...document.querySelectorAll('[data-tl-t="' + id + '"]')].find(el => !el.closest(STORE)) || null;
  const tag = (el, name) => { if (!el.hasAttribute(name)) el.setAttribute(name, prefix + '-' + (++counter)); return el.getAttribute(name); };
  const named = el => [el.getAttribute('aria-label'), typeof el.className === 'string' ? el.className : '', el.id,
                       el.getAttribute('href'), (el.textContent || '').trim().slice(0, 40)].join(' ');
  // up to the body, or to the wrapper standing for it in a copy made per width (it carries the
  // body's classes, such as a theme's "template-slider", which say nothing about the element)
  const inMoving = el => { for (let e = el; e && e !== document.body && !(e.classList && e.classList.contains('tl-w')); e = e.parentElement) {
    const n = e.tagName + ' ' + (typeof e.className === 'string' ? e.className : '') + ' ' + (e.id || '');
    if (MOVING.test(n)) return true; } return false; };
  // seen by the visitor: has a size, is not hidden or see-through, is on the screen and not covered
  const seen = el => {
    if (!el.isConnected || el.closest(STORE)) return false;
    const r = el.getBoundingClientRect();
    if (r.width < 2 || r.height < 2 || r.bottom <= 0 || r.right <= 0 || r.top >= innerHeight || r.left >= innerWidth) return false;
    if (el.checkVisibility && !el.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
    const x = Math.min(Math.max(r.left + r.width / 2, 1), innerWidth - 1), y = Math.min(Math.max(r.top + r.height / 2, 1), innerHeight - 1);
    const hit = document.elementFromPoint(x, y);
    return !!hit && (hit === el || el.contains(hit) || hit.contains(el));
  };
  const ITEMS = 'a,button,li,img,input,summary,[role=menuitem],[role=button],h2,h3,h4,p';
  const visible = () => new Set([...document.body.querySelectorAll(ITEMS)].filter(seen));
  let before = null, observer = null, changes = null, addedNodes = null;
  const open = {};   // id -> { trigger, nodes, attrs: [[el, attr, old]], panels }
  const store = () => {
    let s = document.querySelector(STORE);
    if (!s) { s = document.createElement('div'); s.setAttribute('data-tl-menu-store', ''); s.setAttribute('hidden', '');
              s.setAttribute('style', 'display:none!important'); document.body.appendChild(s); }
    return s;
  };
  // links and buttons are not followed while menus are opened
  window.addEventListener('click', e => {
    const a = e.target.closest && e.target.closest('a[href]');
    if (a && !/^(#|javascript:)/i.test(a.getAttribute('href') || '')) e.preventDefault();
  }, true);
  document.addEventListener('submit', e => e.preventDefault(), true);

  window.__tl = {
    prefix(p) { prefix = p; return true; },
    // menu buttons and links: in the page's header / menu bar, or inside an open menu (within)
    candidates(within) {
      const roots = within ? [...(open[within].nodes), ...open[within].panels].filter(n => n.isConnected) : [document.body];
      const sel = 'a[href],button,[role=button],[aria-haspopup],[aria-expanded],summary,[role=menuitem]';
      const found = [];
      roots.forEach(root => root.querySelectorAll && [root, ...root.querySelectorAll(sel)].forEach(el => {
        if (!el.matches(sel) || found.includes(el) || el.closest(STORE)) return;
        if (!within && !(el.closest('header,nav,[role=navigation],[role=banner],[role=menubar]') || el.getBoundingClientRect().top < 220)) return;
        if (!seen(el) || inMoving(el)) return;
        const name = named(el);
        const popup = el.hasAttribute('aria-haspopup') || el.hasAttribute('aria-expanded') || el.tagName === 'SUMMARY' || el.hasAttribute('aria-controls');
        const words = (el.textContent || '').trim().replace(/\s+/g, ' ');
        const marks = [typeof el.className === 'string' ? el.className : '', el.id, el.getAttribute('href'),
                       el.getAttribute('onclick'), el.getAttribute('aria-label'), el.getAttribute('hreflang') !== null ? 'hreflang' : ''].join(' ');
        if (LANGS.test(words) || TRANSLATE.test(marks) || /[?&](lang|locale|hl)=/i.test(el.getAttribute('href') || '')) return;
        if (CLOSE.test(name) || (SKIP.test(name) && !popup && !MENU.test(el.getAttribute('aria-label') || ''))) return;
        const href = el.getAttribute('href');
        const clickable = el.tagName !== 'A' || !href || /^(#|javascript:)/i.test(href);
        const kind = popup || (clickable && (MENU.test(name) || !(el.textContent || '').trim())) || (clickable && el.tagName === 'BUTTON') ? 'click' : 'link';
        found.push(el);
        el.__tlKind = kind;
      }));
      return found.slice(0, within ? 14 : 30).map(el => ({ id: tag(el, 'data-tl-t'), kind: el.__tlKind,
                                                         label: (el.getAttribute('aria-label') || el.textContent || '').trim().replace(/\s+/g, ' ').slice(0, 30) }));
    },
    point(id) {
      const el = byT(id);
      if (!el || !el.isConnected) return null;
      let r = el.getBoundingClientRect();
      if (r.top < 0 || r.bottom > innerHeight) { el.scrollIntoView({ block: 'center' }); r = el.getBoundingClientRect(); }
      if (!seen(el)) return null;
      return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
    },
    start() {
      before = visible();
      changes = new Map(); addedNodes = [];
      observer = new MutationObserver(list => list.forEach(m => {
        if (m.type === 'attributes') {
          const el = m.target;
          if (!changes.has(el)) changes.set(el, new Map());
          if (!changes.get(el).has(m.attributeName)) changes.get(el).set(m.attributeName, m.oldValue);
        } else m.addedNodes.forEach(n => { if (n.nodeType === 1) addedNodes.push(n); });
      }));
      observer.observe(document.body, { subtree: true, childList: true, attributes: true, attributeOldValue: true,
        attributeFilter: ['class', 'style', 'hidden', 'open', 'aria-expanded', 'aria-hidden', 'data-state', 'data-open',
                          'data-expanded', 'data-active', 'data-visible', 'inert'] });
      return true;
    },
    // what opening the menu changed: { opened, css } or the menu's record
    finish(id, how, within) {
      observer.disconnect();
      const trigger = byT(id);
      const after = visible();
      const fresh = [...after].filter(e => !before.has(e) && !inMoving(e));
      const freshItems = fresh.filter(e => /^(A|BUTTON|LI|INPUT|SUMMARY)$/.test(e.tagName) || e.getAttribute('role') === 'menuitem');
      if (!trigger || freshItems.length < 2) return { opened: false };
      const added = addedNodes.filter(n => n.isConnected && !n.closest(STORE) && !addedNodes.some(o => o !== n && o.isConnected && o.contains(n)));
      const related = el => el === trigger || el.contains(trigger) || fresh.some(f => el.contains(f)) || fresh.includes(el);
      const attrs = [];
      changes.forEach((map, el) => {
        if (!el.isConnected || el === document.body || el === document.documentElement || el.closest(STORE)) return;
        if (added.some(n => n.contains(el)) || inMoving(el) || !related(el)) return;
        map.forEach((old, attr) => { if (old !== el.getAttribute(attr)) attrs.push([el, attr, old]); });
      });
      if (!attrs.length && !added.length) return { opened: true, css: true };
      const panels = fresh.filter(e => !added.some(n => n.contains(e)) && !fresh.some(o => o !== e && o.contains(e))).slice(0, 20);
      open[id] = { trigger, nodes: added, attrs, panels, within };
      return {
        opened: true, css: false, id, how, within: within || null,
        attrs: attrs.map(([el, attr, old]) => ({ e: tag(el, 'data-tl-e'), a: attr, old, now: el.getAttribute(attr) })),
        added: added.map(n => {
          const parent = n.parentNode;
          let next = n.nextElementSibling;
          while (next && added.includes(next)) next = next.nextElementSibling;
          return { k: tag(n, 'data-tl-k'), p: (parent === document.body || parent === document.documentElement) ? 'root' : tag(parent, 'data-tl-e'),
                   b: next ? tag(next, 'data-tl-e') : null };
        }),
        panels: panels.map(el => tag(el, 'data-tl-e'))
      };
    },
    isOpen(id) {
      const o = open[id];
      return !!o && (o.nodes.some(n => n.isConnected) || o.attrs.some(([el, attr, old]) => el.getAttribute(attr) !== old));
    },
    // the opened menu's new parts kept (hidden) in the page, to be put back when the copy opens it
    save(id) {
      const o = open[id];
      if (!o) return false;
      const s = store();
      o.nodes.forEach(n => {
        if (!n.isConnected) return;
        const box = document.createElement('div');
        box.setAttribute('data-tl-m', n.getAttribute('data-tl-k'));
        box.appendChild(n.cloneNode(true));
        s.querySelectorAll('[data-tl-m="' + n.getAttribute('data-tl-k') + '"]').forEach(old => old.remove());
        s.appendChild(box);
      });
      return o.nodes.every(n => n.isConnected) || o.nodes.length === 0;
    },
    // put back as it was, when the site's own closing did not
    revert(id) {
      const o = open[id];
      if (!o) return true;
      o.attrs.forEach(([el, attr, old]) => { if (old === null) el.removeAttribute(attr); else el.setAttribute(attr, old); });
      o.nodes.forEach(n => n.remove());
      return true;
    },
    // the arrangement now, kept in the page; same(): the page is still arranged that way
    mark() { window.__tlMark = this.fingerprint(); return true; },
    same() {
      const a = window.__tlMark, b = this.fingerprint();
      if (!a || a.tags !== b.tags) return false;
      let differing = Math.abs(a.styles.length - b.styles.length);
      for (let i = 0; i < Math.min(a.styles.length, b.styles.length); i++) if (a.styles[i] !== b.styles[i]) differing++;
      return differing / Math.max(a.styles.length, b.styles.length, 1) <= 0.01;
    },
    // the page's arrangement, to see that opening and closing the menus changed nothing
    fingerprint() {
      const els = [...document.body.querySelectorAll('*')].filter(e => !e.closest(STORE) && !inMoving(e)
        && !/^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|LINK|META)$/.test(e.tagName));
      return { tags: els.length, styles: els.map(e => e.getAttribute('style') || '').filter(Boolean) };
    }
  };
  return true;
}"""

MENU_RUNTIME = r"""(function () {
  if (window.__tlMenus) return;
  window.__tlMenus = true;
  var STORE = '[data-tl-menu-store]';
  var menus = {};
  var state = {};
  var timers = {};
  var hover = window.matchMedia && matchMedia('(hover: hover) and (pointer: fine)').matches;
  function find(attr, id) {
    var all = document.querySelectorAll('[' + attr + '="' + id + '"]');
    for (var i = 0; i < all.length; i++) if (!all[i].closest(STORE)) return all[i];
    return null;
  }
  function inside(id, target) {
    var s = state[id], t = find('data-tl-t', id);
    if (!s || !target) return false;
    if (t && t.contains(target)) return true;
    for (var i = 0; i < s.nodes.length; i++) if (s.nodes[i].contains(target)) return true;
    for (var j = 0; j < s.panels.length; j++) if (s.panels[j] && s.panels[j].contains(target)) return true;
    for (var k in state) if (state[k] && menus[k].within === id && inside(k, target)) return true;
    return false;
  }
  function openMenu(id) {
    var m = menus[id], trigger = find('data-tl-t', id);
    if (!m || state[id] || !trigger) return;
    for (var k in state) if (state[k] && menus[k].within === m.within && k !== id) closeMenu(k);
    var nodes = [];
    m.attrs.forEach(function (c) {
      var el = find('data-tl-e', c.e);
      if (!el) return;
      if (c.now === null) el.removeAttribute(c.a); else el.setAttribute(c.a, c.now);
    });
    m.added.forEach(function (g) {
      var parent = g.p === 'root' ? (trigger.closest('.tl-w') || document.body) : find('data-tl-e', g.p);
      var saved = document.querySelector(STORE + ' [data-tl-m="' + g.k + '"]');
      if (!parent || !saved) return;
      var before = g.b ? find('data-tl-e', g.b) : null;
      if (before && before.parentNode !== parent) before = null;
      Array.prototype.forEach.call(saved.childNodes, function (n) {
        var copy = n.cloneNode(true);
        parent.insertBefore(copy, before);
        nodes.push(copy);
      });
    });
    state[id] = { nodes: nodes, panels: m.panels.map(function (p) { return find('data-tl-e', p); }) };
  }
  function closeMenu(id) {
    var m = menus[id];
    if (!m || !state[id]) return;
    for (var k in state) if (state[k] && menus[k].within === id) closeMenu(k);
    state[id].nodes.forEach(function (n) { if (n.parentNode) n.parentNode.removeChild(n); });
    m.attrs.forEach(function (c) {
      var el = find('data-tl-e', c.e);
      if (!el) return;
      if (c.old === null) el.removeAttribute(c.a); else el.setAttribute(c.a, c.old);
    });
    state[id] = null;
  }
  function later(id) {
    clearTimeout(timers[id]);
    timers[id] = setTimeout(function () { closeMenu(id); }, 250);
  }
  function setUp() {
    document.querySelectorAll('script[data-tl-menus]').forEach(function (s) {
      try { var data = JSON.parse(s.textContent); for (var k in data) menus[k] = data[k]; } catch (e) {}
    });
    // a computer: menus that open when pointed at
    document.addEventListener('mouseover', function (e) {
      if (!hover) return;
      var t = e.target.closest && e.target.closest('[data-tl-t]');
      var id = t && !t.closest(STORE) && t.getAttribute('data-tl-t');
      if (id && menus[id] && menus[id].how === 'hover') { clearTimeout(timers[id]); openMenu(id); }
      for (var k in state) {
        if (!state[k] || menus[k].how !== 'hover') continue;
        if (inside(k, e.target)) clearTimeout(timers[k]); else later(k);
      }
    });
    document.addEventListener('click', function (e) {
      var t = e.target.closest && e.target.closest('[data-tl-t]');
      var id = t && !t.closest(STORE) && t.getAttribute('data-tl-t');
      var m = id && menus[id];
      // clicked menus open and close with each click; a pointed-at menu opens with the first tap on a phone
      if (m && (m.how === 'click' || !hover)) {
        if (state[id]) {
          if (m.how === 'click') { e.preventDefault(); closeMenu(id); }
        } else {
          e.preventDefault();
          openMenu(id);
        }
        return;
      }
      for (var k in state) {
        if (!state[k]) continue;
        var close = e.target.closest && e.target.closest('button,[role=button],[aria-label]');
        var name = close ? ((close.getAttribute('aria-label') || '') + ' ' + (close.className || '') + ' ' + (close.textContent || '')) : '';
        if (!inside(k, e.target) || (close && !close.closest('[data-tl-t]') && /close|dismiss|\u00d7|\u2715|\u2716/i.test(name))) closeMenu(k);
      }
    });
    document.addEventListener('keydown', function (e) {
      if (e.key === 'Escape') for (var k in state) if (state[k]) closeMenu(k);
    });
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', setUp); else setUp();
})();"""


def _keeper(files):
    """Keeps the files the page loads (images of a menu that only load when it opens)."""
    def keep(response):
        try:
            kind = response.request.resource_type
            if kind not in KEEP_TYPES or response.status != 200:
                return
            files.add(response.url, response.headers.get("content-type", ""), response.body())
        except Exception:
            pass
    return keep


def _same_arrangement(a: dict, b: dict) -> bool:
    if not a or not b or a["tags"] != b["tags"]:
        return False
    longest = max(len(a["styles"]), len(b["styles"]), 1)
    differing = sum(1 for x, y in zip(a["styles"], b["styles"]) if x != y) + abs(len(a["styles"]) - len(b["styles"]))
    return differing / longest <= 0.01


def _open_menus(page, width: int, phone: bool, deadline: float, known: dict, skip: list = ()) -> dict:
    """Opens the menus of the page at the current width; returns {"records": {id: record},
    "entries": [{id, label, how, css}], "failed": [labels]} (failed: marked as a menu but nothing opened).
    known: menus already opened at another width of the same page (id -> entry), not opened again.
    skip: buttons (by name) that changed the page before (a language switch), not pressed again.
    When pressing a button changed the page and closing did not undo it, it stops there and
    "changed" names that button."""
    view = page.viewport_size or {"width": width, "height": VIEW_HEIGHT}
    rest = {"x": view["width"] / 2, "y": view["height"] - 4}
    records, entries, failed = {}, [], []

    def act(how, point):
        if how == "hover":
            page.mouse.move(point["x"], point["y"])
        elif phone:
            page.touchscreen.tap(point["x"], point["y"])
        else:
            page.mouse.click(point["x"], point["y"])
        page.wait_for_timeout(MENU_WAIT)

    def try_open(cand, within):
        ways = ([] if phone else ["hover"]) + (["click"] if cand["kind"] == "click" or phone else [])
        for how in ways:
            point = page.evaluate("id => window.__tl.point(id)", cand["id"])
            if not point:
                return None
            page.evaluate("() => window.__tl.start()")
            act(how, point)
            result = page.evaluate("([id, how, within]) => window.__tl.finish(id, how, within)", [cand["id"], how, within])
            if result.get("opened"):
                result["how"], result["label"] = how, cand["label"]
                return result
            if how == "hover":
                page.mouse.move(rest["x"], rest["y"])
                page.wait_for_timeout(150)
        return None

    def close(result, back_to):
        menu_id = result.get("id")
        if result["how"] == "hover":
            page.mouse.move(back_to["x"], back_to["y"])
            page.wait_for_timeout(MENU_WAIT)
        elif not menu_id or page.evaluate("id => window.__tl.isOpen(id)", menu_id):
            # clicked again (the site's own toggle); an already closed menu is not clicked, that would open it
            point = page.evaluate("id => window.__tl.point(id)", menu_id or result["trigger"])
            if point:
                act("click", point)
            if menu_id and page.evaluate("id => window.__tl.isOpen(id)", menu_id):
                page.keyboard.press("Escape")
                page.wait_for_timeout(MENU_WAIT)
        if menu_id and page.evaluate("id => window.__tl.isOpen(id)", menu_id):
            page.evaluate("id => window.__tl.revert(id)", menu_id)
            page.wait_for_timeout(150)

    def explore(cand):
            result = try_open(cand, None)
            if not result:
                if cand["kind"] == "click" and re.search(r"menu|nav|categor|shop", cand["label"], re.I):
                    failed.append(cand["label"] or "menu")
                return
            result["trigger"] = cand["id"]
            entries.append({"id": cand["id"], "label": cand["label"], "how": result["how"], "css": result.get("css", False)})
            if result.get("css"):
                close(result, rest)
                return
            records[result["id"]] = result
            page.evaluate("id => window.__tl.save(id)", result["id"])
            # menus inside the open menu (a phone menu's sections, a flyout)
            parent_point = page.evaluate("id => window.__tl.point(id)", cand["id"]) or rest
            for inner in page.evaluate("id => window.__tl.candidates(id)", result["id"]):
                if time.time() > deadline or not page.evaluate("id => window.__tl.isOpen(id)", result["id"]):
                    break
                found = try_open(inner, result["id"])
                if not found:
                    continue
                found["trigger"] = inner["id"]
                if not found.get("css"):
                    records[found["id"]] = found
                    page.evaluate("id => window.__tl.save(id)", found["id"])
                close(found, parent_point)
            if page.evaluate("id => window.__tl.isOpen(id)", result["id"]):
                page.evaluate("id => window.__tl.save(id)", result["id"])  # again, with the inner menus marked
            close(result, rest)

    page.mouse.move(rest["x"], rest["y"])
    page.evaluate("() => window.__tl.mark()")
    for number, cand in enumerate(page.evaluate("() => window.__tl.candidates(null)")):
        if time.time() > deadline:
            break
        if cand["id"] in known:
            entries.append({**known[cand["id"]], "at": width})
            continue
        key = cand["label"] or f"item {number + 1}"
        if key in skip:
            continue
        try:
            explore(cand)
        except Exception as e:
            logger.info(f"menu {cand.get('label')!r} at {width}px: {type(e).__name__}: {e}")
        try:
            changed = not page.evaluate("() => window.__tl.same()")
        except Exception:
            changed = True
        if changed:
            logger.info(f"pressing {key!r} at {width}px changed the page")
            return {"records": records, "entries": entries, "failed": failed, "changed": key}
    page.mouse.move(rest["x"], rest["y"])
    page.evaluate("() => window.scrollTo(0, 0)")
    page.wait_for_timeout(200)
    for record in records.values():
        record["at"] = width
    for entry in entries:
        entry["at"] = width
    return {"records": records, "entries": entries, "failed": failed}


def _copy_menus(page, url: str, width: int, phone: bool, widths: list, skip: list = ()) -> dict:
    """Opens the page's menus at each of widths (the page's own width first, back to it at the
    end). Returns {"records": {...}, "by_width": {width: {"entries", "failed"}}}; {"changed": name}
    when pressing that button changed the page; None when the page did not come back exactly as
    it was otherwise (in both cases the caller loads it again in a fresh browser)."""
    page.evaluate(EXPLORE_JS)
    page.evaluate("p => window.__tl.prefix(p)", f"w{width}")
    page.evaluate("() => window.scrollTo(0, 0)")
    page.wait_for_timeout(200)
    before = page.evaluate("() => window.__tl.fingerprint()")
    records, by_width, known = {}, {}, {}
    for at in widths:
        if at != width:
            page.set_viewport_size({"width": at, "height": VIEW_HEIGHT})
            page.wait_for_timeout(800)
        found = _open_menus(page, at, phone, time.time() + MENU_TIME, known, skip)
        if found.get("changed"):
            return {"changed": found["changed"]}
        records.update(found["records"])
        known.update({entry["id"]: entry for entry in found["entries"]})
        by_width[at] = {"entries": found["entries"], "failed": found["failed"]}
    if widths != [width]:
        page.set_viewport_size({"width": width, "height": VIEW_HEIGHT})
        page.wait_for_timeout(800)
        page.evaluate("() => window.scrollTo(0, 0)")
        page.wait_for_timeout(200)
    after = page.evaluate("() => window.__tl.fingerprint()")
    if not _same_arrangement(before, after):
        logger.warning(f"{url} at {width}px: opening the menus changed the page, copied without them")
        return None
    return {"records": records, "by_width": by_width}


def _with_menus(html: str, records: dict) -> str:
    """The copy's page with its menus' records and the script that opens them."""
    if not records:
        return html
    data = json.dumps(records, separators=(",", ":")).replace("</", "<\\/")
    block = (f'<script type="application/json" data-tl-menus>{data}</script>\n'
             f"<script data-tl-menu-runtime>{MENU_RUNTIME}</script>\n")
    at = html.lower().rfind("</body>")
    return html[:at] + block + html[at:] if at >= 0 else html + block


def _rewrite_page(browser, url: str, mapping: dict, width: int = None, fingerprints: dict = None,
                  files: Files = None, menus: dict = None, menu_widths: list = None) -> str:
    """Opens the page again (files now known) at one screen width and returns the static copy's
    HTML as the site arranged it for that width (and its arrangement's fingerprint in
    fingerprints[width], when a dict is given). With menus (a dict), the page's menus are opened
    and copied too (at menu_widths, default: this width), and what was found is put in
    menus[width]."""
    width = width or WIDTHS[0]
    context = _fresh_context(browser, width=width)
    try:
        page = context.new_page()
        if files is not None:
            page.on("response", _keeper(files))
        page.goto(url, wait_until="load", timeout=LOAD_TIMEOUT)
        _settle(page)
        if fingerprints is not None:
            try:
                fingerprints[width] = page.evaluate(FINGERPRINT_JS)
            except Exception:
                pass
        found = None
        if menus is not None:
            skip = []
            for attempt in range(MENU_TRIES):
                try:
                    found = _copy_menus(page, url, width, width == PHONE_WIDTH, menu_widths or [width], skip)
                except Exception as e:
                    logger.warning(f"menus of {url} at {width}px: {type(e).__name__}: {e}")
                    found = None
                if found is not None and not found.get("changed"):
                    break
                # The page was changed (a language switch...): loaded again in a fresh browser, as
                # a site may remember the choice (a cookie) and show it changed on reload too
                context.close()
                context = _fresh_context(browser, width=width)
                page = context.new_page()
                if files is not None:
                    page.on("response", _keeper(files))
                page.goto(url, wait_until="load", timeout=LOAD_TIMEOUT)
                _settle(page)
                if found is None or attempt == MENU_TRIES - 1:
                    found = None
                    break
                skip.append(found["changed"])
                found = None
            if found is not None and skip:
                found["skipped_buttons"] = skip
            menus[width] = found or {"records": {}, "by_width": {}, "skipped": True}
            if files is not None:
                mapping = {**mapping, **files.path_map()}  # images a menu loaded when it opened
        sizes = ""
        if menus is not None and width == WIDTHS[0]:
            # the copy made at this width is the one every screen gets (unless copied per width)
            try:
                sizes = _script_sizes(page, width)
            except Exception as e:
                logger.warning(f"sizes of {url}: {type(e).__name__}: {e}")
                page.evaluate(SIZES_JS, "clear")
        _first_slides(page)
        # Addresses are made relative to the copy's root (index.html sits there)
        html = page.evaluate(REWRITE_JS, mapping)
        if sizes:
            at = html.lower().find("</head>")
            block = f'<style data-tl-sizes>{sizes}</style>'
            html = html[:at] + block + html[at:] if at >= 0 else block + html
        return _with_menus(html, found["records"]) if found else html
    finally:
        context.close()


# ---- one copy per screen width --------------------------------------------------------
#
# Some sites (Wix, Squarespace...) arrange the page with their own scripts for each screen width,
# or show phones a separate mobile site. A copy without scripts can hold only one arrangement, so
# for such a site the page holds the site's arrangement for every width: each in its own
# <div class="tl-w tl-w-<width>">, with that arrangement's CSS put under that class, and plain CSS
# shows only the one that fits the screen. A site that arranges itself with CSS alone (Shopify
# themes) is the same at every width and keeps a single copy.

VARIANT_CSS_NODE = re.compile(
    r"""<link\b[^>]*\brel=["']?[^"'>]*stylesheet[^>]*>|<style\b[^>]*>.*?</style>""", re.I | re.S)
HTML_PARTS = re.compile(r"<html\b([^>]*)>.*?<head\b[^>]*>(.*?)</head>\s*<body\b([^>]*)>(.*)</body>", re.I | re.S)
STATEMENT = re.compile(
    r"""\s*@(?:import|charset|namespace)\b(?:'[^']*'|"[^"]*"|url\((?:'[^']*'|"[^"]*"|[^)]*)\)|[^;{}'"])*;?""", re.I)


def _attr(attrs: str, name: str):
    m = re.search(r"""\b%s\s*=\s*("([^"]*)"|'([^']*)'|([^\s>]+))""" % re.escape(name), attrs or "", re.I)
    return None if not m else (m.group(2) if m.group(2) is not None else (m.group(3) if m.group(3) is not None else m.group(4)))


def _closing_brace(css: str, start: int) -> int:
    depth, quote, k = 0, None, start
    while k < len(css):
        ch = css[k]
        if quote:
            if ch == quote and css[k - 1] != "\\":
                quote = None
        elif ch in "\"'":
            quote = ch
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return k
        k += 1
    return len(css)


def _split_selectors(head: str) -> list:
    parts, depth, cur = [], 0, ""
    for ch in head:
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append(cur)
            cur = ""
        else:
            cur += ch
    parts.append(cur)
    return [p.strip() for p in parts if p.strip()]


FIRST_COMPOUND = re.compile(r"(?:\.[\w-]+|\[[^\]]+\]|:{1,2}[\w-]+(?:\([^)]*\))?)+(?=[\s>+~]|$)")


def _scope_selector(sel: str, scope: str, own: set = None) -> str:
    """sel under scope (the wrapper that stands for the page's body). own: the classes the
    wrapper carries (the page's html and body classes). A rule that tests one of them without
    naming body (".layout-full-width #Wrapper", ".button-custom .button") also matches on the
    wrapper itself, as it matched on the body."""
    rest, root = sel, False
    while True:
        m = re.match(r"(?::root|html|body)(?![\w-])", rest, re.I)
        if not m:
            break
        rest, root = rest[m.end():], True
        if re.match(r"\s+(?::root|html|body)(?![\w-])", rest, re.I):
            rest = rest.lstrip()
    if root:
        return scope + rest
    if own:
        m = FIRST_COMPOUND.match(sel)
        classes = re.findall(r"\.([\w-]+)", re.sub(r"\([^)]*\)", "", m.group(0))) if m else []
        if classes and all(c in own for c in classes):
            return f"{scope}{sel},{scope} {sel}"
    return f"{scope} {sel}"


ROOT_ONLY = re.compile(r"^(?::root|html)(?![\w-])", re.I)


def _scope_css(css: str, scope: str, roots: list = None, own: set = None):
    """(the @import lines, the rules put under scope: body becomes scope itself). Rules for the
    page root (html, :root) stay on the root, where rem sizes are measured from (a theme's
    html{font-size:62.5%} sizes all its text): they are added to roots (with their @media) when
    a list is given, so the caller can show them only for that arrangement's screens.
    own: the classes the scope element carries (see _scope_selector)."""
    imports = []

    def block(text, media=()):
        out, i = [], 0
        while i < len(text):
            m = STATEMENT.match(text, i)
            if m and m.group(0).strip().startswith("@"):
                if m.group(0).strip().lower().startswith("@import"):
                    imports.append(m.group(0).strip())
                i = m.end()
                continue
            j = min([x for x in (text.find("{", i), text.find(";", i), text.find("}", i)) if x != -1], default=-1)
            if j == -1:
                break
            if text[j] != "{":
                i = j + 1
                continue
            head = text[i:j].strip()
            close = _closing_brace(text, j)
            inner = text[j + 1:close]
            if head.startswith(("@media", "@supports", "@container", "@layer", "@document")):
                out.append(head + "{" + block(inner, media + (head,)) + "}")
            elif head.startswith("@"):
                out.append(head + "{" + inner + "}")
            else:
                selectors = _split_selectors(head)
                on_root = [x for x in selectors if ROOT_ONLY.match(x) and not re.search(r"\bbody\b|\s", x)]
                if roots is not None and on_root:
                    rule = ",".join(on_root) + "{" + inner + "}"
                    for wrapper in reversed(media):
                        rule = wrapper + "{" + rule + "}"
                    roots.append(rule)
                    selectors = [x for x in selectors if x not in on_root]
                sels = [_scope_selector(x, scope, own) for x in selectors]
                if sels:
                    out.append(",".join(sels) + "{" + inner + "}")
            i = close + 1
        return "\n".join(out)

    body = block(re.sub(r"/\*.*?\*/", "", css or "", flags=re.S))
    return imports, body


def _styles_of(html: str) -> list:
    return re.findall(r"""\sstyle="([^"]*)\"""", html or "")


def _needs_variants(variants: dict, fingerprints: dict = None) -> bool:
    """True when the site is arranged differently per width (not by CSS alone). With the
    widths' fingerprints (FINGERPRINT_JS), parts that move by themselves are left out, so a
    Shopify store with a scrolling top bar or a slider keeps its single copy."""
    widths = sorted(variants, reverse=True)
    if fingerprints and all(w in fingerprints for w in widths):
        base = fingerprints[widths[0]]
        for width in widths[1:]:
            other = fingerprints[width]
            if base["tags"] and abs(other["tags"] - base["tags"]) / base["tags"] > 0.05:
                return True
            longest = max(len(other["styles"]), len(base["styles"]), 1)
            differing = sum(1 for a, b in zip(base["styles"], other["styles"]) if a != b) \
                + abs(len(other["styles"]) - len(base["styles"]))
            if differing / longest > VARIANT_STYLE_SHARE:
                return True
        return False
    base = variants[widths[0]]
    base_styles, base_tags = _styles_of(base), len(re.findall(r"<[a-z]", base, re.I))
    for width in widths[1:]:
        other = variants[width]
        tags = len(re.findall(r"<[a-z]", other, re.I))
        if base_tags and abs(tags - base_tags) / base_tags > 0.05:
            return True
        styles = _styles_of(other)
        longest = max(len(styles), len(base_styles), 1)
        differing = sum(1 for a, b in zip(base_styles, styles) if a != b) + abs(len(styles) - len(base_styles))
        if differing / longest > VARIANT_STYLE_SHARE:
            return True
    return False


def _width_conditions(widths: list) -> dict:
    """Which screens get which captured width: {width: media condition}, the nearest captured
    width (phones by their screen)."""
    widths = sorted(widths, reverse=True)
    conditions = {}
    for i, width in enumerate(widths):
        upper = (widths[i - 1] + width) / 2 if i > 0 else None
        lower = (width + widths[i + 1]) / 2 if i + 1 < len(widths) else None
        cond = " and ".join(filter(None, [f"(min-width:{lower}px)" if lower else "",
                                          f"(max-width:{upper - 0.02:.2f}px)" if upper else ""]))
        if PHONE_WIDTH in widths and width != PHONE_WIDTH:
            cond = f"{cond or '(min-width:0px)'} and (min-device-width:580px)"
        elif width == PHONE_WIDTH and cond:
            cond = f"{cond}, (max-device-width:579.98px)"
        conditions[width] = cond
    return conditions


def _combine_variants(variants: dict, folder: str) -> str:
    """One page holding every width's arrangement (see above). Linked stylesheets of the copy get
    a scoped twin per width next to them (<file>.tlw<width>.css)."""
    widths = sorted(variants, reverse=True)
    parts = {}
    for width in widths:
        m = HTML_PARTS.search(variants[width])
        if not m:
            return variants[widths[0]]
        parts[width] = {"html": m.group(1), "head": m.group(2), "body_attrs": m.group(3), "body": m.group(4)}

    imports, head_css, external = [], [], []

    conditions = _width_conditions(widths)
    roots = {width: [] for width in widths}
    # the classes each wrapper carries: the page's html and body classes of that width
    own = {width: set(" ".join(filter(None, [_attr(parts[width]["html"], "class"), _attr(parts[width]["body_attrs"], "class")])).split())
           for width in widths}

    def scoped_node(node, width):
        scope = f".tl-w-{width}"
        if node.lower().startswith("<style"):
            open_tag = node[:node.index(">") + 1]
            found, body = _scope_css(node[len(open_tag):-len("</style>")], scope, roots[width], own[width])
            imports.extend(found)
            return f"{open_tag}{body}</style>"
        href = _attr(node, "href") or ""
        path = href.split("?")[0].split("#")[0]
        source = os.path.normpath(os.path.join(folder, path))
        if not path or re.match(r"^([a-z][a-z0-9+.\-]*:|//)", href, re.I) or not source.startswith(os.path.abspath(folder) + os.sep) \
                or not os.path.isfile(source):
            if node not in external:
                external.append(node)
            return ""
        twin = f"{os.path.splitext(path)[0]}.tlw{width}.css"
        twin_file = os.path.join(folder, twin)
        if not os.path.exists(twin_file):
            twin_roots = []
            with open(source, encoding="utf-8", errors="replace") as fh:
                found, body = _scope_css(fh.read(), scope, twin_roots, own[width])
            cond = conditions.get(width)
            root_css = "\n".join(twin_roots)
            if root_css and cond:
                root_css = f"@media {cond}{{{root_css}}}"
            with open(twin_file, "w", encoding="utf-8") as fh:
                fh.write("\n".join(found + [root_css, body]))
        media = _attr(node, "media")
        return f'<link rel="stylesheet" href="{twin}"' + (f' media="{media}"' if media else "") + ">"

    wrappers = []
    for width in widths:
        part = parts[width]
        # values a site's script writes on the page root (<html style="--header-height:173px">):
        # kept on the root, for this arrangement's screens
        root_style = html_lib.unescape(_attr(part["html"], "style") or "").strip()
        if root_style:
            roots[width].append("html{" + root_style.replace("}", "") + "}")
        for node in VARIANT_CSS_NODE.findall(part["head"]):
            head_css.append(scoped_node(node, width))
        body = VARIANT_CSS_NODE.sub(lambda m, w=width: scoped_node(m.group(0), w), part["body"])
        classes = " ".join(filter(None, [f"tl-w tl-w-{width}", _attr(part["html"], "class"), _attr(part["body_attrs"], "class")]))
        extra = ""
        for name, source in (("style", part["body_attrs"]), ("dir", part["html"]), ("dir", part["body_attrs"])):
            value = _attr(source, name)
            if value and f' {name}="' not in extra:
                extra += f' {name}="{value}"'
        # data-* of the page root and body (a theme's CSS may test html[data-...] / body[data-...])
        for source in (part["html"], part["body_attrs"]):
            for name, value in re.findall(r'\s(data-[\w-]+)\s*=\s*"([^"]*)"', source or ""):
                if f' {name}="' not in extra:
                    extra += f' {name}="{value}"'
        wrappers.append(f'<div class="{classes}"{extra}>\n{body}\n</div>')

    rules = [".tl-w{display:none}"]
    for width in widths:
        cond = conditions[width]
        rules.append(f"@media {cond}{{.tl-w-{width}{{display:block}}}}" if cond else f".tl-w-{width}{{display:block}}")
    # each arrangement's rules for the page root (html / :root), only on its screens
    root_rules = []
    for width in widths:
        if roots[width]:
            css = "\n".join(roots[width])
            root_rules.append(f"@media {conditions[width]}{{{css}}}" if conditions[width] else css)
    viewport_re = r"""<meta\b[^>]*\bname=["']?viewport[^>]*>"""
    phone_viewport = re.search(viewport_re, parts.get(PHONE_WIDTH, {}).get("head", ""), re.I)
    viewport = phone_viewport.group(0) if phone_viewport else '<meta name="viewport" content="width=device-width, initial-scale=1">'
    base_head = VARIANT_CSS_NODE.sub("", parts[widths[0]]["head"])
    base_head = re.sub(viewport_re, "", base_head, flags=re.I)
    head = (viewport + "\n" + base_head + "\n"
            + ("<style>" + "\n".join(dict.fromkeys(imports)) + "</style>\n" if imports else "")
            + "\n".join(external) + "\n" + "\n".join(n for n in head_css if n)
            + ("\n<style>" + "\n".join(root_rules) + "</style>" if root_rules else "")
            + "\n<style>html,body{margin:0;padding:0}" + "".join(rules) + "</style>")
    lang = _attr(parts[widths[0]]["html"], "lang")
    return (f'<!DOCTYPE html>\n<html{f" lang={chr(34)}{lang}{chr(34)}" if lang else ""}>\n<head>\n{head}\n</head>\n'
            f"<body>\n" + "\n".join(wrappers) + "\n</body>\n</html>\n")


# ---- pixel check ----------------------------------------------------------------

class _QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_head(self):
        # Files are saved without their query; serve them whatever query is asked
        self.path = self.path.split("?")[0]
        return super().send_head()


def _serve(folder: str):
    handler = partial(_QuietHandler, directory=folder)
    server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def _shot(browser, url: str, width: int, port=None, watch: bool = False) -> dict:
    """Full-page picture plus the page's sections. For the copy (port set) also the files it
    could not load: 'failed' (not in the copy) and 'outside' (still loaded from another site)."""
    context = _fresh_context(browser, allow_local_port=port, width=width)
    failed, outside = set(), set()
    try:
        page = context.new_page()
        if port or watch:
            # port: the copy served here ('failed' = not in the copy, 'outside' = still from another
            # site); watch: a finished store, where every file that does not load counts as failed
            def on_response(response):
                try:
                    kind = response.request.resource_type
                    host = urlsplit(response.url).hostname
                    if kind not in KEEP_TYPES:
                        return
                    if response.status >= 400 and (watch or host == "127.0.0.1"):
                        failed.add(response.url)
                    elif port and host != "127.0.0.1" and response.ok:
                        outside.add(response.url)
                except Exception:
                    pass
            page.on("response", on_response)
        if width != PHONE_WIDTH:
            page.set_viewport_size({"width": width, "height": VIEW_HEIGHT})
        page.goto(url, wait_until="load", timeout=LOAD_TIMEOUT)
        _settle(page)
        videos = page.evaluate(VIDEOS_JS)
        _first_slides(page)  # sliders on their first slide, as the copy shows them
        page.add_style_tag(content=FREEZE_CSS)
        page.evaluate(FREEZE_JS)
        page.wait_for_timeout(500)
        info = page.evaluate(BLOCKS_JS)
        png = page.screenshot(full_page=True)
    finally:
        context.close()
    return {"image": Image.open(io.BytesIO(png)).convert("RGB"), "blocks": info.get("blocks") or [],
            "broken": info.get("broken") or [], "failed": sorted(failed), "outside": sorted(outside),
            "videos": videos or []}


def _under(key: str, keys) -> bool:
    return any(key.startswith(k + ">") for k in keys)


def _find_problems(live: dict, copy: dict) -> list:
    """Sections that are missing, extra or a different height in the copy, top to bottom.
    Only the innermost section that explains a difference is named."""
    a = {b["k"]: b for b in live["blocks"]}
    b = {c["k"]: c for c in copy["blocks"]}
    dynamic = {k for k, v in a.items() if v["dyn"]} | {k for k, v in b.items() if v["dyn"]}
    problems = []

    def add(kind, key, block):
        problems.append({
            "kind": kind, "section": block["n"], "text": block["t"], "y": block["y"],
            "original_height": a[key]["h"] if key in a and a[key]["v"] else 0,
            "copy_height": b[key]["h"] if key in b and b[key]["v"] else 0,
            "changes_by_itself": key in dynamic or _under(key, dynamic),
        })

    missing = [k for k, v in a.items() if v["v"] and v["h"] > 2 and not (k in b and b[k]["v"])]
    missing = [k for k in missing if not _under(k, missing)]
    for k in missing:
        add("missing", k, a[k])

    extra = [k for k, v in b.items() if v["v"] and v["h"] > 2 and not (k in a and a[k]["v"])]
    extra = [k for k in extra if not _under(k, extra)]
    for k in extra:
        add("extra", k, b[k])

    gone = missing + extra
    sized = [k for k in a if k in b and a[k]["v"] and b[k]["v"]
             and abs(a[k]["h"] - b[k]["h"]) > SIZE_TOLERANCE and not _under(k, gone)]
    for k in sized:
        if not any(o.startswith(k + ">") for o in sized):  # a section inside explains it
            add("height", k, a[k])

    problems.sort(key=lambda p: (p["changes_by_itself"], p["y"]))
    return problems[:MAX_PROBLEMS]


def _problem_text(p: dict) -> str:
    what = f'{p["section"]}' + (f' "{p["text"][:40]}"' if p["text"] else "")
    if p["kind"] == "missing":
        line = f"missing in the copy: {what} ({p['original_height']}px tall in the original, at {p['y']}px)"
    elif p["kind"] == "extra":
        line = f"extra in the copy: {what} ({p['copy_height']}px tall, at {p['y']}px; not shown in the original)"
    else:
        line = f"different height: {what} (original {p['original_height']}px, copy {p['copy_height']}px, at {p['y']}px)"
    return line + (" [changes by itself: slider/marquee/timer]" if p["changes_by_itself"] else "")


def _bands(diff: Image.Image) -> list:
    """Rows of the page that differ, merged: [[from_y, to_y, percent different, from_x, to_x], ...]"""
    rows = []
    for top in range(0, diff.height, BAND):
        strip = diff.crop((0, top, diff.width, min(top + BAND, diff.height)))
        changed = strip.histogram()[255]
        share = 100 * changed / (strip.width * strip.height)
        if share >= 0.5:
            box = strip.getbbox() or (0, 0, diff.width, 0)
            if rows and rows[-1][1] == top:
                rows[-1][1] = top + strip.height
                rows[-1][2] = round(max(rows[-1][2], share), 1)
                rows[-1][3], rows[-1][4] = min(rows[-1][3], box[0]), max(rows[-1][4], box[2])
            else:
                rows.append([top, top + strip.height, round(share, 1), box[0], box[2]])
    return rows[:20]


def _areas(rows: list, live_blocks: list) -> list:
    """Where the page differs, in words: each band of different rows with the smallest section of
    the live page that holds it (its name and first words), so the report says what to fix."""
    areas = []
    for row in rows:
        top, bottom, share = row[0], row[1], row[2]
        left, right = (row[3], row[4]) if len(row) > 4 else (0, 10 ** 6)
        fits_x = lambda b: b.get("x", 0) <= left + 20 and b.get("x", 0) + b.get("w", 10 ** 6) >= right - 20
        holders = [b for b in live_blocks if b.get("v") and b["h"] > 0 and fits_x(b)
                   and b["y"] <= top + 20 and b["y"] + b["h"] >= bottom - 20]
        inside = [b for b in live_blocks if b.get("v") and b["h"] > 0 and top <= b["y"] < bottom]
        best = min(holders, key=lambda b: b["h"]) if holders else (max(inside, key=lambda b: b["h"]) if inside else None)
        areas.append({"from": top, "to": bottom, "share": share,
                      "section": best["n"] if best else "", "text": (best or {}).get("t", "")[:60],
                      "changes_by_itself": bool(best and best.get("dyn"))})
    return areas


def _jpeg(image: Image.Image, width: int) -> str:
    if image.width != width:
        image = image.resize((width, max(1, round(image.height * width / image.width))), Image.LANCZOS)
    if image.height > PREVIEW_MAX_HEIGHT:
        image = image.crop((0, 0, image.width, PREVIEW_MAX_HEIGHT))
    out = io.BytesIO()
    image.save(out, "JPEG", quality=72, optimize=True, progressive=True)
    return base64.b64encode(out.getvalue()).decode()


def _keep_images(previews, folder, name, width, original, copy, diff):
    """original / copy / copy with the differences in red: as JPEG for the preview page and,
    in the local test, as PNG in <folder>/_check."""
    marked = copy.copy()
    marked.paste(Image.new("RGB", marked.size, (255, 0, 0)), (0, 0), diff)
    if folder:
        out = os.path.join(folder, "_check")
        os.makedirs(out, exist_ok=True)
        original.save(os.path.join(out, f"{name}-{width}-original.png"))
        copy.save(os.path.join(out, f"{name}-{width}-copy.png"))
        marked.save(os.path.join(out, f"{name}-{width}-diff.png"))
    if width in PREVIEW_WIDTHS:
        size = PREVIEW_WIDTHS[width]
        previews.setdefault(name, {})[str(width)] = {
            "original": _jpeg(original, size), "copy": _jpeg(copy, size), "diff": _jpeg(marked, size)}


def _compare(original: Image.Image, copy: Image.Image, save=None) -> dict:
    """Pixel comparison of two full-page pictures."""
    width = max(original.width, copy.width)
    height = max(original.height, copy.height)
    a = Image.new("RGB", (width, height), "white")
    b = Image.new("RGB", (width, height), "white")
    a.paste(original, (0, 0))
    b.paste(copy, (0, 0))
    diff = ImageChops.difference(a, b).convert("L").point(lambda v: 255 if v > DIFF_THRESHOLD else 0)
    changed = sum(diff.histogram()[255:])
    box = diff.getbbox()
    first_screen = diff.crop((0, 0, width, min(VIEW_HEIGHT, height)))
    first_changed = first_screen.histogram()[255]
    if save:
        save(a, b, diff)
    return {
        "match": round(100 * (1 - changed / (width * height)), 3),
        "first_screen_match": round(100 * (1 - first_changed / (first_screen.width * first_screen.height)), 3),
        "different_rows": _bands(diff),
        "original_height": original.height,
        "copy_height": copy.height,
        "first_difference": list(box) if box else None,
    }


def _fix_files(folder: str, live_url: str, copy_shot: dict, client: httpx.Client, sources: dict,
               live_shot: dict = None) -> list:
    """Fetches the files the copy could not load and puts them in the copy. Returns what was fixed.
    sources: copy path -> the address it was copied from. A file that is broken on the live
    page too is left as it is (the copy must look like the original, not better)."""
    fixed = []
    broken_live = set((live_shot or {}).get("broken") or [])
    origin = "{0.scheme}://{0.netloc}".format(urlsplit(live_url))
    folder = os.path.abspath(folder)
    # 1. a copied file that is missing, or a path of their site the copy does not have (/cdn/shop/x.png)
    for url in sorted(set(copy_shot["failed"]) | {u for u in copy_shot["broken"] if urlsplit(u).hostname == "127.0.0.1"}):
        parts = urlsplit(url)
        rel = unquote(parts.path).lstrip("/")
        target = os.path.normpath(os.path.join(folder, rel))
        if not rel or not target.startswith(folder + os.sep) or os.path.exists(target):
            continue
        source = sources.get(rel) or (origin + parts.path + (f"?{parts.query}" if parts.query else ""))
        fetched = _fetch(client, source)
        if fetched:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as fh:
                fh.write(fetched[1])
            fixed.append(f"fetched {parts.path}")
    # 2. still loaded from another site: saved in the copy and the page pointed at it
    for url in copy_shot["outside"]:
        if url in broken_live:
            continue
        fetched = _fetch(client, url)
        if not fetched:
            continue
        rel = _local_path(url, fetched[0])
        target = os.path.join(folder, rel)
        if not os.path.exists(target):
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as fh:
                fh.write(fetched[1])
        if _point_at(folder, url, rel):
            fixed.append(f"copied {url[:120]}")
    return fixed


def _point_at(folder: str, url: str, rel: str) -> bool:
    """Replaces the address url with the copy's file rel in the pages and CSS files."""
    changed = False
    variants = {url, url.replace("&", "&amp;")}
    for root, _dirs, names in os.walk(folder):
        if os.path.basename(root) == "_check":
            continue
        for name in names:
            if not name.endswith((".html", ".css")):
                continue
            path = os.path.join(root, name)
            with open(path, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
            if not any(v in text for v in variants):
                continue
            here = os.path.relpath(root, folder).replace(os.sep, "/")
            target = rel if here == "." else posixpath.relpath(rel, here)
            for v in variants:
                text = text.replace(v, target)
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(text)
            changed = True
    return changed


def _better_copy(browser, folder: str, live_url: str, single: str, per_width: str) -> tuple:
    """The one copy and the one-copy-per-width version of a page, each compared with the live
    page at every checked width: (the html with the higher average match, "one" | "per width")."""
    names = {"one": "__tl_one.html", "per width": "__tl_per_width.html"}
    for kind, html in (("one", single), ("per width", per_width)):
        with open(os.path.join(folder, names[kind]), "w", encoding="utf-8") as fh:
            fh.write(html)
    server = _serve(folder)
    port = server.server_address[1]
    scores = {"one": 0.0, "per width": 0.0}
    try:
        for width in WIDTHS:
            live = _shot(browser, live_url, width)
            for kind in scores:
                copy = _shot(browser, f"http://127.0.0.1:{port}/{names[kind]}", width, port=port)
                scores[kind] += _compare(live["image"], copy["image"])["match"]
    except Exception as e:
        logger.warning(f"comparing one copy and per width for {live_url}: {e}")
    finally:
        server.shutdown()
        for name in names.values():
            try:
                os.remove(os.path.join(folder, name))
            except OSError:
                pass
    kept = "per width" if scores["per width"] > scores["one"] else "one"
    logger.info(f"{live_url}: one copy {round(scores['one'] / len(WIDTHS), 2)}%, "
                f"per width {round(scores['per width'] / len(WIDTHS), 2)}% -> kept {kept}")
    return (per_width if kept == "per width" else single), kept


def _check_one(browser, port, live_url, file_name, width, live_shot, save):
    copy_shot = _shot(browser, f"http://127.0.0.1:{port}/{file_name}", width, port=port)
    result = _compare(live_shot["image"], copy_shot["image"], save=save)
    problems = _find_problems(live_shot, copy_shot)
    result["problems"] = problems
    result["different_areas"] = _areas(result["different_rows"], live_shot["blocks"])
    broken_live = set(live_shot["broken"])
    not_loaded = set(copy_shot["failed"]) | set(copy_shot["broken"])
    result["missing_files"] = sorted(not_loaded - broken_live)[:30]
    result["broken_on_live"] = sorted(not_loaded & broken_live)[:30]
    result["outside_files"] = copy_shot["outside"][:30]
    # A video playing on the live page that does not play in the copy is a difference too
    live_playing = [v for v in live_shot.get("videos") or [] if v.get("playing")]
    copy_playing = sum(1 for v in copy_shot.get("videos") or [] if v.get("playing"))
    result["videos_not_playing"] = [v["src"] for v in live_playing[copy_playing:]][:10]
    return result, copy_shot


def _menu_plan(menus: dict, per_width: bool) -> dict:
    """Which menus the copy should open at each checked width: {width: {"entries", "failed",
    "skipped"}}. One copy for all screens: the menus opened on the computer page at the nearest
    width; one copy per width: those of that width's own page."""
    plan = {}
    for width in WIDTHS:
        source = menus.get(width if per_width else WIDTHS[0]) or {}
        by_width = source.get("by_width") or {}
        nearest = min(by_width, key=lambda w: abs(w - width)) if by_width else None
        found = by_width.get(nearest) or {}
        plan[width] = {"entries": found.get("entries") or [], "failed": found.get("failed") or [],
                       "skipped": bool(source.get("skipped"))}
    return plan


def _check_menus(browser, port: int, file_name: str, width: int, plan: dict) -> dict:
    """Opens each menu found on the live site in the copy, the way the live site opened it:
    {"found", "working", "not_working": [labels], "failed_live": [labels], "skipped"}."""
    entries = plan.get("entries") or []
    result = {"found": len(entries), "working": 0, "not_working": [], "failed_live": plan.get("failed") or [],
              "skipped": plan.get("skipped", False)}
    if not entries:
        return result
    phone = width == PHONE_WIDTH
    context = _fresh_context(browser, allow_local_port=port, width=width)
    try:
        page = context.new_page()
        if not phone:
            page.set_viewport_size({"width": width, "height": VIEW_HEIGHT})
        page.goto(f"http://127.0.0.1:{port}/{file_name}", wait_until="load", timeout=LOAD_TIMEOUT)
        _settle(page)
        page.evaluate(EXPLORE_JS)
        view = page.viewport_size or {"width": width, "height": VIEW_HEIGHT}
        rest = {"x": view["width"] / 2, "y": view["height"] - 4}
        for entry in entries:
            opened = False
            try:
                page.mouse.move(rest["x"], rest["y"])
                page.evaluate("() => window.scrollTo(0, 0)")
                page.wait_for_timeout(150)
                point = page.evaluate("id => window.__tl.point(id)", entry["id"])
                if point:
                    page.evaluate("() => window.__tl.start()")
                    if entry["how"] == "hover" and not phone:
                        page.mouse.move(point["x"], point["y"])
                    elif phone:
                        page.touchscreen.tap(point["x"], point["y"])
                    else:
                        page.mouse.click(point["x"], point["y"])
                    page.wait_for_timeout(MENU_WAIT)
                    opened = bool(page.evaluate("([id, how]) => window.__tl.finish(id, how, null)",
                                                [entry["id"], entry["how"]]).get("opened"))
                    page.keyboard.press("Escape")
                    if entry["how"] == "click":
                        page.wait_for_timeout(100)
                    page.mouse.move(rest["x"], rest["y"])
                    page.wait_for_timeout(MENU_WAIT)
            except Exception as e:
                logger.info(f"menu {entry.get('label')!r} in the copy at {width}px: {type(e).__name__}: {e}")
            if opened:
                result["working"] += 1
            else:
                result["not_working"].append(entry.get("label") or "menu")
    finally:
        context.close()
    return result


def _pixel_check(browser, pages: dict, folder: str, save_png: bool, sources: dict = None,
                 menus: dict = None) -> tuple:
    """Returns (report, previews). Checks every page and width, fetches the files the copy
    could not load, and checks again (live pictures are taken once and kept)."""
    server = _serve(folder)
    port = server.server_address[1]
    report, previews, live = {}, {}, {}
    try:
        with httpx.Client(headers={"User-Agent": USER_AGENT}, timeout=20, follow_redirects=True) as client:
            for name, (live_url, file_name) in pages.items():
                report[name] = {}
                for width in WIDTHS:
                    save = partial(_keep_images, previews, folder if save_png else None, name, width)
                    try:
                        live[(name, width)] = _shot(browser, live_url, width)
                        result, copy_shot = _check_one(browser, port, live_url, file_name, width,
                                                       live[(name, width)], save)
                        fixes = []
                        for _round in range(FIX_ROUNDS):
                            if not (copy_shot["failed"] or copy_shot["outside"] or copy_shot["broken"]):
                                break
                            done = _fix_files(folder, live_url, copy_shot, client, sources or {},
                                              live[(name, width)])
                            if not done:
                                break
                            fixes.extend(done)
                            result, copy_shot = _check_one(browser, port, live_url, file_name, width,
                                                           live[(name, width)], save)
                        result["fixed"] = fixes[:30]
                        plan = (menus or {}).get(name, {}).get(width)
                        if plan:
                            try:
                                result["menus"] = _check_menus(browser, port, file_name, width, plan)
                            except Exception as e:
                                logger.warning(f"menus of {file_name} at {width}px: {type(e).__name__}: {e}")
                        report[name][str(width)] = result
                    except Exception as e:
                        report[name][str(width)] = {"error": f"{type(e).__name__}: {e}"[:200]}
    finally:
        server.shutdown()
    return report, previews


WIDTH_NAMES = {"1440": "computer 1440px", "1280": "laptop 1280px", "768": "tablet 768px", "390": "phone 390px"}


def report_text(report: dict) -> str:
    """The report in plain text, to read or paste."""
    lines = []
    for page, widths in report.items():
        for width, r in widths.items():
            head = f"{page} / {WIDTH_NAMES.get(width, width)}: "
            if "error" in r:
                lines.append(head + "could not check (" + r["error"] + ")")
                continue
            lines.append(head + f"{r['match']}% match, first screen {r['first_screen_match']}%, "
                                f"height original {r['original_height']}px / copy {r['copy_height']}px")
            for p in r.get("problems") or []:
                lines.append("  - " + _problem_text(p))
            for a in r.get("different_areas") or []:
                what = a["section"] + (f' "{a["text"][:40]}"' if a.get("text") else "")
                lines.append(f"  - looks different at {a['from']}-{a['to']}px ({a['share']}% of it): {what or 'page'}"
                             + (" [changes by itself: slider/marquee/timer]" if a.get("changes_by_itself") else ""))
            for f in r.get("missing_files") or []:
                lines.append("  - file not in the copy: " + f[:160])
            for f in r.get("outside_files") or []:
                lines.append("  - still loaded from another site: " + f[:160])
            for f in r.get("videos_not_playing") or []:
                lines.append("  - video plays on the live site but not in the copy: " + f[:160])
            for f in r.get("broken_on_live") or []:
                lines.append("  - broken on the live site too (left as it is): " + f[:160])
            for f in r.get("fixed") or []:
                lines.append("  - fixed: " + f)
            m = r.get("menus")
            if m:
                if m.get("skipped"):
                    lines.append("  - menus: not copied (opening them changed the live page)")
                elif m["found"]:
                    lines.append(f"  - menus: {m['found']} with sub-menus, "
                                 + ("all open in the copy" if not m["not_working"] else
                                    f"{m['working']} open in the copy; not opening: " + ", ".join(m["not_working"][:8])))
                if m.get("failed_live"):
                    lines.append("  - menus that did not open on the live site either: " + ", ".join(m["failed_live"][:8]))
            if not (r.get("problems") or r.get("missing_files") or r.get("outside_files")
                    or r.get("videos_not_playing") or r.get("different_areas")) and r["match"] >= 99.9:
                lines.append("  - no differences")
    return "\n".join(lines)


# ---- main ---------------------------------------------------------------------------

def _folder_files(folder: str) -> list:
    """Every file of the copy (after the fixes), for the package."""
    out = []
    for root, dirs, names in os.walk(folder):
        dirs[:] = [d for d in dirs if d != "_check"]
        for name in names:
            path = os.path.join(root, name)
            rel = os.path.relpath(path, folder).replace(os.sep, "/")
            kind = "text/html" if rel.endswith(".html") else (mimetypes.guess_type(rel)[0] or "application/octet-stream")
            with open(path, "rb") as fh:
                out.append({"path": rel, "content_type": kind, "data": base64.b64encode(fh.read()).decode()})
    return out


def _launch(p):
    launch = {"args": ["--no-sandbox", "--disable-dev-shm-usage"]}
    if os.environ.get("CHROMIUM_PATH"):  # a system Chrome instead of Playwright's own (tests)
        launch["executable_path"] = os.environ["CHROMIUM_PATH"]
    return p.chromium.launch(**launch)


def check_store(live_url: str, store_url: str) -> dict:
    """The finished store against the live site it was copied from (home page, every width):
    pixel match, sections that differ, every photo, video or other file the store could not
    load, and videos that play on the live site but not in the store. Run after the store is
    made, so a fault anywhere between the copy and the store is found, not only in the copy.

      { "report": {"home": {"1440": {...}, ...}}, "report_text": "...", "missing_files": [...] }
    """
    live_url, store_url = check_url(live_url), check_url(store_url)
    started = time.time()
    widths = {}
    with sync_playwright() as p:
        browser = _launch(p)
        try:
            for width in WIDTHS:
                try:
                    live = _shot(browser, live_url, width)
                    store = _shot(browser, store_url, width, watch=True)
                    result = _compare(live["image"], store["image"])
                    result["problems"] = _find_problems(live, store)
                    result["different_areas"] = _areas(result["different_rows"], live["blocks"])
                    broken_live = set(live["broken"])
                    not_loaded = set(store["failed"]) | set(store["broken"])
                    result["missing_files"] = sorted(not_loaded - broken_live)[:50]
                    result["broken_on_live"] = sorted(not_loaded & broken_live)[:30]
                    result["outside_files"] = []
                    live_playing = [v for v in live.get("videos") or [] if v.get("playing")]
                    store_playing = sum(1 for v in store.get("videos") or [] if v.get("playing"))
                    result["videos_not_playing"] = [v["src"] for v in live_playing[store_playing:]][:10]
                    widths[str(width)] = result
                except Exception as e:
                    widths[str(width)] = {"error": f"{type(e).__name__}: {e}"[:200]}
        finally:
            browser.close()
    report = {"home": widths}
    missing = sorted({f for r in widths.values() for f in r.get("missing_files") or []})
    logger.info(f"Checked {store_url} against {live_url} in {round(time.time() - started)}s: {len(missing)} missing files")
    return {"report": report, "report_text": report_text(report), "missing_files": missing}


def capture_site(url: str, pixel_check: bool = True, keep_folder: str = None) -> dict:
    url = check_url(url)
    started = time.time()
    files = Files()

    with sync_playwright() as p:
        browser = _launch(p)
        try:
            links = _capture_page(browser, url, files)
            targets = {"home": url}
            for name in ("product", "collection"):
                if links.get(name):
                    targets[name] = links[name]
                    try:
                        _capture_page(browser, links[name], files)
                    except CaptureError as e:
                        logger.warning(str(e))
                        targets.pop(name)
            for live in targets.values():  # what phones get (a separate mobile site keeps other files)
                try:
                    _capture_page(browser, live, files, phone=True)
                except Exception as e:
                    logger.warning(f"phone view of {live}: {e}")

            _fetch_partial(files)
            _complete_css(files)
            mapping = files.path_map()

            names = {"home": "index.html", "product": "product.html", "collection": "collection.html"}
            variants, fingerprints = {}, {}
            menus = {}  # the home page's menus, by the width of the page they were copied on
            for name, live in targets.items():
                variants[name], fingerprints[name] = {}, {}
                # menus: only the home page is used as a page of the store
                extra = {"files": files, "menus": menus} if name == "home" else {}
                for width in WIDTHS:
                    try:
                        variants[name][width] = _rewrite_page(
                            browser, live, mapping, width=width, fingerprints=fingerprints[name],
                            menu_widths=[width] + (MENU_NARROW if width == WIDTHS[0] else []), **extra)
                    except Exception as e:
                        logger.warning(f"{live} at {width}px: {e}")
                # a site arranged by scripts per width: also the other common screen widths
                if len(variants[name]) > 1 and _needs_variants(variants[name], fingerprints[name]):
                    for width in [w for w in VARIANT_WIDTHS if w not in variants[name]]:
                        try:
                            variants[name][width] = _rewrite_page(browser, live, mapping, width=width, **extra)
                        except Exception as e:
                            logger.warning(f"{live} at {width}px: {e}")
                if WIDTHS[0] not in variants[name]:
                    variants[name][WIDTHS[0]] = _rewrite_page(browser, live, mapping, **extra)

            folder = keep_folder or tempfile.mkdtemp(prefix="capture-")
            os.makedirs(folder, exist_ok=True)  # a page with no saved files still writes its HTML here
            for entry in files.by_url.values():
                target = os.path.join(folder, entry["path"])
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with open(target, "wb") as fh:
                    fh.write(entry["data"])
            pages, kept_per_width = {}, {}
            for name, by_width in variants.items():
                checked = {w: v for w, v in by_width.items() if w in WIDTHS}
                multi = len(checked) > 1 and _needs_variants(checked, fingerprints.get(name))
                single = by_width[WIDTHS[0]]
                pages[name] = _combine_variants(by_width, folder) if multi else single
                if multi and pixel_check:
                    # never worse than one copy: both are checked against the live page, the
                    # better one is kept
                    pages[name], kept = _better_copy(browser, folder, targets[name], single, pages[name])
                    multi = kept == "per width"
                kept_per_width[name] = multi
                logger.info(f"{name}: {'one copy per width' if multi else 'one copy'} ({sorted(by_width)})")
                with open(os.path.join(folder, names[name]), "w", encoding="utf-8") as fh:
                    fh.write(pages[name])

            report, previews = {}, {}
            if pixel_check:
                report, previews = _pixel_check(browser, {n: (targets[n], names[n]) for n in pages}, folder,
                                                save_png=bool(keep_folder),
                                                sources={e["path"]: u for u, e in files.by_url.items()},
                                                menus={"home": _menu_plan(menus, kept_per_width.get("home"))})
            package_files = _folder_files(folder)
        finally:
            browser.close()
            if not keep_folder and "folder" in locals():
                shutil.rmtree(folder, ignore_errors=True)

    package = {
        "source": url,
        "index": "index.html",
        "pages": {name: names[name] for name in pages},
        "links": targets,
        "map": {},
        "files": package_files,
        "site": {k: str(v)[:300] for k, v in (links.get("site") or {}).items()},
        "report": report,
        "report_text": report_text(report),
        "previews": previews,
        "stats": {"files": len(files.by_url), "bytes": files.total, "seconds": round(time.time() - started, 1)},
    }
    logger.info(f"Captured {url}: {package['stats']} pages={list(pages)}")
    return package


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    if len(sys.argv) < 2:
        print("python -m app.services.site_capture https://yourstore.com [folder]")
        sys.exit(1)
    out = sys.argv[2] if len(sys.argv) > 2 else tempfile.mkdtemp(prefix="capture-")
    result = capture_site(sys.argv[1], keep_folder=out)
    print(json.dumps({"folder": out, "pages": result["pages"], "links": result["links"], "site": result["site"],
                      "stats": result["stats"]}, indent=2))
    print("\n" + result["report_text"])