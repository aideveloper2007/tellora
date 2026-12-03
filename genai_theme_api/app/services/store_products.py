"""Reads the real products of a live store from its web address.

    find_products("https://yourstore.com") -> {
        "platform": "shopify" | "woocommerce" | "pages",
        "currency": "INR" | None,
        "categories": [{"handle", "name", "description_html", "image"}],
        "products": [{
            "handle", "name", "description_html", "vendor", "type", "tags": [],
            "images": [url], "options": [{"name", "values": []}],
            "variants": [{"options": [], "price": "499.00", "compare_at_price": "699.00" | None,
                          "sku", "available": bool, "image": url | None}],
            "categories": [handle], "url"
        }]
    }

Tried in this order:
  1. Shopify      /products.json and /collections.json (public on every Shopify store)
  2. WooCommerce  /wp-json/wc/store/v1/products (public Store API; prices come in paise/cents)
  3. Any site     the sitemap's product pages, read from their JSON-LD "Product" data

Test it on its own:
    python -m app.services.store_products https://yourstore.com
"""
import html
import json
import logging
import re
import os
import sys
import time
from decimal import Decimal, InvalidOperation
from urllib.parse import urljoin, urlsplit

import httpx

from app.services.web_guard import check_url, is_public_url

logger = logging.getLogger(__name__)

MAX_PRODUCTS = 5000
MAX_PAGES_FALLBACK = 100
USER_AGENT = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
              "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
LD_JSON = re.compile(r'<script[^>]+type=["\']application/ld\+json["\'][^>]*>(.*?)</script>', re.S | re.I)
SITEMAP_LOC = re.compile(r"<loc>\s*([^<\s]+)\s*</loc>", re.I)
PRODUCT_PATH = re.compile(r"/(products?|item|p)/[^/]+/?$", re.I)


# Stores (Shopify above all) refuse requests that come too fast ("429 Too Many Requests"),
# so requests to one store are spaced out, and a 429 is waited out and tried again.
MIN_GAP = 0.7            # seconds between two requests
RETRIES_429 = 4          # tries again after a 429, waiting Retry-After or 5, 10, 20, 40 seconds
MAX_WAIT = 45            # longest single wait, seconds
BROWSER_HEADERS = {
    "User-Agent": USER_AGENT,
    "Accept-Language": "en-IN,en;q=0.9",
    "Accept-Encoding": "gzip, deflate",
    "Sec-Fetch-Site": "none",
    "Sec-Fetch-Mode": "navigate",
    "Sec-Fetch-Dest": "document",
}


class ProductsError(Exception):
    pass


class PoliteClient:
    """httpx.Client that spaces out its requests and waits out "too many requests" answers.
    rate_limited stays True when a store kept answering 429 after every retry."""

    def __init__(self, retries=RETRIES_429):
        self._client = httpx.Client(headers=BROWSER_HEADERS, timeout=25, follow_redirects=True)
        self._last = 0.0
        self._retries = retries
        self.rate_limited = False

    def get(self, url, headers=None):
        # Once a store has refused us, every further plain request would be refused too:
        # answer at once, so the caller can switch to the browser without waiting
        if self.rate_limited:
            return httpx.Response(429, request=httpx.Request("GET", url))
        response = None
        for attempt in range(self._retries + 1):
            pause = MIN_GAP - (time.monotonic() - self._last)
            if pause > 0:
                time.sleep(pause)
            self._last = time.monotonic()
            response = self._client.get(url, headers=headers)
            if response.status_code != 429:
                return response
            if attempt == self._retries:
                break
            wait = _retry_after(response.headers.get("retry-after"), 5 * (2 ** attempt))
            logger.info(f"429 from {urlsplit(url).netloc}, waiting {wait}s (try {attempt + 1} of {self._retries})")
            time.sleep(wait)
        self.rate_limited = True
        return response

    def close(self):
        self._client.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


class _BrowserResponse:
    def __init__(self, status, content_type, text):
        self.status_code = status
        self.headers = {"content-type": content_type or ""}
        self.text = text or ""

    def json(self):
        return json.loads(self.text)


# Reads an address from inside the open store page, so the request is the browser's own
FETCH_JS = """async (url) => {
  try {
    const r = await fetch(url, { credentials: 'include', headers: { 'Accept': 'application/json, text/html;q=0.9, */*;q=0.8' } });
    return { status: r.status, type: r.headers.get('content-type') || '', text: await r.text() };
  } catch (e) { return { status: 0, type: '', text: '' }; }
}"""


class BrowserClient:
    """Reads a store's addresses through a real browser (Playwright), for stores that refuse
    plain requests from a server (Shopify answers 429 to them). Same get() as PoliteClient;
    only addresses on the store's own site are read."""

    def __init__(self, root):
        from playwright.sync_api import sync_playwright
        from app.services.site_capture import TRACKERS
        self._host = urlsplit(root).hostname
        self._last = 0.0
        self.rate_limited = False
        self._pw = sync_playwright().start()
        launch = {"args": ["--no-sandbox", "--disable-dev-shm-usage"]}
        if os.environ.get("CHROMIUM_PATH"):
            launch["executable_path"] = os.environ["CHROMIUM_PATH"]
        self._browser = self._pw.chromium.launch(**launch)
        context = self._browser.new_context(user_agent=USER_AGENT, locale="en-US", service_workers="block")

        # Own rules (not the design copier's, which blocks "?page=2" load-more requests):
        # only private addresses and trackers are blocked
        def guard(route):
            url = route.request.url
            if url.startswith(("data:", "blob:")):
                return route.continue_()
            if not is_public_url(url) or TRACKERS.search(url):
                return route.abort()
            return route.continue_()
        context.route("**/*", guard)
        self._page = context.new_page()
        self._page.goto(root, wait_until="load", timeout=60_000)
        self._host = urlsplit(self._page.url).hostname or self._host  # after redirects (www.)

    def get(self, url, headers=None):
        bare = lambda h: (h or "").lower().removeprefix("www.")
        if bare(urlsplit(url).hostname) != bare(self._host):
            return _BrowserResponse(404, "", "")
        parts = urlsplit(url)
        path = parts.path + (f"?{parts.query}" if parts.query else "")
        result = None
        for attempt in range(RETRIES_429 + 1):
            pause = MIN_GAP - (time.monotonic() - self._last)
            if pause > 0:
                time.sleep(pause)
            self._last = time.monotonic()
            result = self._page.evaluate(FETCH_JS, path)
            if result["status"] != 429:
                break
            if attempt < RETRIES_429:
                time.sleep(min(MAX_WAIT, 5 * (2 ** attempt)))
        else:
            self.rate_limited = True
        return _BrowserResponse(result["status"], result["type"], result["text"])

    def close(self):
        try:
            self._browser.close()
        finally:
            self._pw.stop()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


def _retry_after(value, default):
    try:
        return max(1, min(MAX_WAIT, int(float(value))))
    except (TypeError, ValueError):
        return min(MAX_WAIT, default)


def _money(value) -> str:
    if value in (None, ""):
        return None
    try:
        return str(Decimal(str(value)).quantize(Decimal("0.01")))
    except InvalidOperation:
        return None


def _minor(value, digits: int) -> str:
    """WooCommerce gives 49900 with minor unit 2 for 499.00."""
    if value in (None, ""):
        return None
    try:
        return str((Decimal(str(value)) / (Decimal(10) ** digits)).quantize(Decimal("0.01")))
    except InvalidOperation:
        return None


def _plain_tags(tags):
    if isinstance(tags, str):
        tags = tags.split(",")
    return [t.strip() for t in tags or [] if str(t).strip()]


def _get_json(client, url):
    if not is_public_url(url):
        return None
    try:
        r = client.get(url, headers={"Accept": "application/json"})
        if r.status_code == 200 and "json" in r.headers.get("content-type", ""):
            return r.json()
    except (httpx.HTTPError, ValueError):
        pass
    return None


def _get_text(client, url):
    if not is_public_url(url):
        return None
    try:
        r = client.get(url)
        if r.status_code == 200:
            return r.text
    except httpx.HTTPError:
        pass
    return None


# ---- Shopify ---------------------------------------------------------------------

def _shopify_currency(client, root):
    text = _get_text(client, root)
    if text:
        m = re.search(r'Shopify\.currency\s*=\s*\{[^}]*"active"\s*:\s*"([A-Z]{3})"', text) \
            or re.search(r'"currency(?:Code)?"\s*:\s*"([A-Z]{3})"', text)
        if m:
            return m.group(1)
    return None


def _shopify_product(p, root):
    images = [i.get("src") for i in p.get("images") or [] if i.get("src")]
    image_by_id = {i.get("id"): i.get("src") for i in p.get("images") or []}
    options = [{"name": o.get("name"), "values": o.get("values") or []} for o in p.get("options") or []
               if not (o.get("name") == "Title" and o.get("values") == ["Default Title"])]
    variants = []
    for v in p.get("variants") or []:
        values = [v.get(k) for k in ("option1", "option2", "option3") if v.get(k)]
        if values == ["Default Title"]:
            values = []
        compare = _money(v.get("compare_at_price"))
        price = _money(v.get("price"))
        variants.append({
            "options": values,
            "price": price,
            "compare_at_price": compare if compare and price and Decimal(compare) > Decimal(price) else None,
            "sku": v.get("sku") or None,
            "available": bool(v.get("available", True)),
            "image": image_by_id.get(v.get("image_id")) or (v.get("featured_image") or {}).get("src"),
        })
    return {
        "handle": p.get("handle"),
        "name": html.unescape(p.get("title") or ""),
        "description_html": p.get("body_html") or "",
        "vendor": p.get("vendor") or None,
        "type": p.get("product_type") or None,
        "tags": _plain_tags(p.get("tags")),
        "images": images,
        "options": options,
        "variants": variants,
        "categories": [],
        "url": urljoin(root, f"/products/{p.get('handle')}"),
    }


def _shopify(client, root):
    first = _get_json(client, urljoin(root, "/products.json?limit=250&page=1"))
    if not isinstance(first, dict) or "products" not in first:
        return None
    raw, page, batch = [], 1, first.get("products") or []
    while batch and len(raw) < MAX_PRODUCTS:
        raw.extend(batch)
        if len(batch) < 250:
            break
        page += 1
        batch = (_get_json(client, urljoin(root, f"/products.json?limit=250&page={page}")) or {}).get("products") or []
        logger.info(f"{root}: products page {page}: {len(batch)}")
    products = {p["handle"]: _shopify_product(p, root) for p in raw[:MAX_PRODUCTS] if p.get("handle")}

    categories = []
    data = _get_json(client, urljoin(root, "/collections.json?limit=250")) or {}
    for c in (data.get("collections") or [])[:100]:
        handle = c.get("handle")
        if not handle or handle in ("all", "frontpage"):
            continue
        categories.append({"handle": handle, "name": html.unescape(c.get("title") or handle),
                           "description_html": c.get("body_html") or "",
                           "image": (c.get("image") or {}).get("src")})
        members, page = [], 1
        while len(members) < MAX_PRODUCTS:
            batch = (_get_json(client, urljoin(root, f"/collections/{handle}/products.json?limit=250&page={page}")) or {}).get("products") or []
            members.extend(batch)
            if len(batch) < 250:
                break
            page += 1
        for m in members:
            if m.get("handle") in products:
                products[m["handle"]]["categories"].append(handle)

    return {"platform": "shopify", "currency": _shopify_currency(client, root),
            "categories": categories, "products": list(products.values())}


# ---- WooCommerce ---------------------------------------------------------------

def _woo(client, root):
    base = urljoin(root, "/wp-json/wc/store/v1/products")
    first = _get_json(client, f"{base}?per_page=100&page=1")
    if not isinstance(first, list):
        return None
    raw, page, batch = [], 1, first
    while batch and len(raw) < MAX_PRODUCTS:
        raw.extend(batch)
        if len(batch) < 100:
            break
        page += 1
        batch = _get_json(client, f"{base}?per_page=100&page={page}") or []

    currency = None
    products, categories = [], {}
    for p in raw[:MAX_PRODUCTS]:
        prices = p.get("prices") or {}
        digits = int(prices.get("currency_minor_unit") or 2)
        currency = currency or prices.get("currency_code")
        price = _minor(prices.get("price"), digits)
        regular = _minor(prices.get("regular_price"), digits)
        compare = regular if regular and price and Decimal(regular) > Decimal(price) else None
        options = [{"name": a.get("name"), "values": [t.get("name") for t in a.get("terms") or []]}
                   for a in p.get("attributes") or [] if a.get("has_variations")]
        variants = []
        for v in p.get("variations") or []:
            variants.append({"options": [a.get("value") for a in v.get("attributes") or []],
                             "price": price, "compare_at_price": compare, "sku": None,
                             "available": bool(p.get("is_in_stock", True)), "image": None})
        if not variants:
            variants = [{"options": [], "price": price, "compare_at_price": compare, "sku": p.get("sku") or None,
                         "available": bool(p.get("is_in_stock", True)), "image": None}]
        cats = []
        for c in p.get("categories") or []:
            handle = c.get("slug")
            if handle and handle != "uncategorized":
                categories.setdefault(handle, {"handle": handle, "name": html.unescape(c.get("name") or handle),
                                               "description_html": "", "image": None})
                cats.append(handle)
        products.append({
            "handle": p.get("slug"),
            "name": html.unescape(p.get("name") or ""),
            "description_html": p.get("description") or p.get("short_description") or "",
            "vendor": None, "type": None,
            "tags": [t.get("name") for t in p.get("tags") or [] if t.get("name")],
            "images": [i.get("src") for i in p.get("images") or [] if i.get("src")],
            "options": options, "variants": variants, "categories": cats,
            "url": p.get("permalink"),
        })
    return {"platform": "woocommerce", "currency": currency,
            "categories": list(categories.values()), "products": products}


# ---- any site (sitemap + JSON-LD) ----------------------------------------------

def _ld_products(text):
    found = []
    for block in LD_JSON.findall(text or ""):
        try:
            data = json.loads(block.strip())
        except ValueError:
            continue
        stack = data if isinstance(data, list) else [data]
        while stack:
            item = stack.pop()
            if isinstance(item, list):
                stack.extend(item)
                continue
            if not isinstance(item, dict):
                continue
            kind = item.get("@type")
            kinds = kind if isinstance(kind, list) else [kind]
            if "Product" in kinds or "ProductGroup" in kinds:
                found.append(item)
            elif "@graph" in item:
                stack.extend(item["@graph"] if isinstance(item["@graph"], list) else [item["@graph"]])
    return found


def _sitemap_urls(client, root):
    seen, urls = set(), []
    queue = [urljoin(root, "/sitemap.xml"), urljoin(root, "/product-sitemap.xml"), urljoin(root, "/sitemap_index.xml")]
    while queue and len(seen) < 30:
        sm = queue.pop(0)
        if sm in seen:
            continue
        seen.add(sm)
        text = _get_text(client, sm) or ""
        for loc in SITEMAP_LOC.findall(text):
            loc = html.unescape(loc)
            if urlsplit(loc).hostname != urlsplit(root).hostname:
                continue
            if loc.endswith(".xml") or "sitemap" in loc.rsplit("/", 1)[-1]:
                queue.append(loc)
            elif PRODUCT_PATH.search(urlsplit(loc).path):
                urls.append(loc)
    return list(dict.fromkeys(urls))[:MAX_PAGES_FALLBACK]


def _pages(client, root):
    currency, products = None, []
    for url in _sitemap_urls(client, root):
        for item in _ld_products(_get_text(client, url)):
            offers = item.get("offers") or {}
            offers = offers if isinstance(offers, list) else [offers]
            flat = []
            for o in offers:  # AggregateOffer holds a list of offers
                flat.extend(o.get("offers") if isinstance(o.get("offers"), list) else [o])
            variants = []
            for o in flat or [{}]:
                currency = currency or o.get("priceCurrency")
                price = _money(o.get("price") or o.get("lowPrice"))
                variants.append({"options": [], "price": price, "compare_at_price": None,
                                 "sku": o.get("sku") or item.get("sku"),
                                 "available": "OutOfStock" not in str(o.get("availability", "")), "image": None})
            images = item.get("image") or []
            images = [images] if isinstance(images, (str, dict)) else images
            images = [i.get("url") if isinstance(i, dict) else i for i in images]
            brand = item.get("brand")
            handle = urlsplit(url).path.rstrip("/").rsplit("/", 1)[-1]
            products.append({
                "handle": handle, "name": html.unescape(item.get("name") or handle),
                "description_html": html.escape(item.get("description") or ""),
                "vendor": brand.get("name") if isinstance(brand, dict) else brand,
                "type": None, "tags": [], "images": [urljoin(url, i) for i in images if i],
                "options": [], "variants": variants if len(variants) == 1 else variants[:1],
                "categories": [], "url": url,
            })
            break
    if not products:
        return None
    return {"platform": "pages", "currency": currency, "categories": [], "products": products}


# ---- main ---------------------------------------------------------------------------

def find_products(url: str) -> dict:
    root = check_url(url)
    parts = urlsplit(root)
    root = f"{parts.scheme}://{parts.netloc}/"
    # Plain requests first (fast). A store that refuses them (429) is read through the browser.
    with PoliteClient(retries=0) as client:
        result = _read_all(client, root)
        refused = client.rate_limited
    if result:
        return result
    if refused:
        logger.info(f"{root} refuses plain requests, reading it through the browser")
        try:
            with BrowserClient(root) as client:
                result = _read_all(client, root)
                refused = client.rate_limited
        except Exception as e:
            logger.warning(f"Browser reading failed for {root}: {type(e).__name__}: {e}")
        if result:
            return result
        if refused:
            raise ProductsError("The store is limiting requests right now. Please try again in a few minutes")
    raise ProductsError("We could not find products on that address")


def _read_all(client, root):
    for reader in (_shopify, _woo, _pages):
        try:
            result = reader(client, root)
        except Exception as e:  # a broken reply from one platform must not stop the next
            logger.warning(f"{reader.__name__} failed for {root}: {type(e).__name__}: {e}")
            result = None
        if result and result["products"]:
            logger.info(f"{root}: {result['platform']} {len(result['products'])} products, "
                        f"{len(result['categories'])} categories via {type(client).__name__}")
            return result
    return None


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    if len(sys.argv) < 2:
        print("python -m app.services.store_products https://yourstore.com")
        sys.exit(1)
    data = find_products(sys.argv[1])
    print(json.dumps({"platform": data["platform"], "currency": data["currency"],
                      "products": len(data["products"]), "categories": [c["name"] for c in data["categories"]],
                      "first": data["products"][0]}, indent=2, ensure_ascii=False)[:3000])