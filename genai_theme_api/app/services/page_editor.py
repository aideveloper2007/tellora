"""Page editor: turns a store owner's request in the builder chat into changes to
their home page sections ("add a categories section", "show 16 products", "add a slider",
"add this video https://youtu.be/...", "countdown for our Diwali sale until 2 November",
"remove the story", "change the headline to ..."), their header menu ("add Dresses to
the menu", "remove Blog") and the top bar ("change the top bar to ...", "hide it").

The answer is checked again by the Rails app (PageLayout, PagePlan) before it is
saved, so this module only has to describe the change.
"""
import json
import logging
from datetime import date
from typing import Any, Dict, List

from app.services.claude_llm import get_claude_llm

logger = logging.getLogger(__name__)

SECTION_TYPES = """
hero        Big welcome at the top. Words in texts.hero. Only once.
promises    Three short promises (delivery, returns...). Only once.
story       The shop's story with a photo. Words in texts.story. Only once.
steps       "How it works" in 3-4 steps. Words in texts.steps. Only once.
banner      Large banner with a photo and a button. Words in texts.banner. Only once.
products    Grid of the newest products. Settings: count (4-24), title, subtitle.
collection  Grid of products from ONE category. Settings: category (a permalink from
            the category list), count (4-24), title, subtitle.
categories  Picture tiles of the store's categories. Settings: count (2-12), title, subtitle.
faq         Questions and answers. Settings: title, items [{question, answer}] (max 8).
text        A block of text. Settings: title, text (paragraphs separated by a blank line).
reviews     Customer reviews. Settings: title, items [{quote, name}]. ONLY with reviews
            the owner wrote in their request, word for word. Never invent a review.
slider      Big photo slides at the very top (usually instead of hero). Settings: slides
            [{title, text, cta, link}] (max 5). Leave slides [] to show the hero and the top
            categories automatically. link: a path like "/products" or "/t/<permalink>".
            Photos are uploaded by the owner in the builder's Photos panel. Only once.
video       A video. Settings: url (a YouTube, Vimeo, or https .mp4 address the OWNER gave;
            never invent one), title, text. Without a url from the owner, do not add it:
            ask for the link in reply. Only once.
look        "Shop the look": one big photo with 2-4 products beside it. Settings: title,
            text, count (2-4), category (optional permalink). Only once.
brands      Brand logos or names. Settings: title, items [{name, link}] (max 12). Only brand
            names the owner gave or that appear in the categories/description. Logos are
            uploaded in the Photos panel. Only once.
countdown   An offer with a live timer. Settings: title, text, ends_at ("YYYY-MM-DD" or
            "YYYY-MM-DDTHH:MM", in the future), cta, link. Only offers the owner asked for;
            never invent discounts. Hidden by itself when it ends. Only once.
"""

PROMPT = """You edit the home page of an online store called "{store_name}".
About the store: {description}

The page is a list of sections, top to bottom. These section types exist:
{types}

The page now:
{sections}

Words of the existing sections (texts):
{texts}

Categories in this store (name -> permalink):
{categories}

The store has {product_count} products.

The header menu now (label | kind | target), top to bottom:
{menu}
{menu_note}
The top bar (a thin line of text above the header) now says:
\"\"\"{announcement}\"\"\"

The header layout now: {header_layout}
  (logo-centered = store name / logo on top in the middle with the menu below;
   nav-centered = logo on the left, menu in the middle, icons on the right, one row;
   left = logo on the left with the menu right after it)

Today is {today}.

The owner asks:
\"\"\"{request}\"\"\"

Decide what kind of request this is:
- "layout": add, remove, move or change sections, their settings, the words of
  hero/products/story/steps/banner, the header menu or the top bar. You can do it.
- "design": only colours, fonts, style, mood, spacing, photos' look. Not for you.
- "both": a layout part AND a design part. Do the layout part; put the design part,
  in the owner's words, in design_request.
- "unsupported": something the page cannot do (a map, a pop-up, a new page, a section
  type not in the list, a category that does not exist...). Say so kindly in reply and
  suggest the closest thing that is possible.
- Photos: the owner changes photos in the builder's Photos panel (left side, under
  Design). When they ask to change a photo, say so in reply (kind "unsupported").

Rules:
- Return the COMPLETE new list in "sections" (all sections, in order), not only the changes.
- Keep every section and setting the owner did not ask to change exactly as it is.
- Use only the section types above. hero, promises, story, steps, banner at most once.
- A "collection" must use a permalink from the category list. If the owner names a
  category that is not in the list, do not add it: say so in reply.
- If the store has fewer products than a count asked for, set the count anyway and
  mention in reply that more will show as products are added.
- Write any new words (FAQ answers, text, titles) for this store, in the language the
  owner writes in, short and concrete. FAQ answers must not promise things you do not
  know (prices, delivery times, policies): keep them general or ask the owner in reply
  to check them.
- Reviews: only quotes the owner wrote in the request. Never invent reviews or names.
- "texts" holds only fields you change, e.g. {{"hero": {{"title": "..."}}}}. Use the
  field names that already exist.
- Header menu: only when the owner asks to change it. Return the COMPLETE new menu in "menu"
  (max 7 items, top to bottom). Each item: {{"label": "...", "kind": "...", "target": "..."}} where
  kind is "shop_all" (all products, target ""), "blog" (target ""), "category" (target = a
  permalink from the category list), or "url" (target = a path on this store starting with "/",
  e.g. "/contact", or a full https:// address). Keep the items the owner did not ask to change.
  A category not in the list cannot be added: say so in reply. Leave "menu" null when the
  menu is not changed.
- Top bar: only when the owner asks. "announcement" = the new words (short, max 140 characters,
  the owner's language), or "" to hide the bar. Leave it null when it is not changed. Never
  promise offers, prices or delivery times the owner did not write.
- Header layout: only when the owner asks where the logo / store name / menu should sit
  ("logo on the left", "name in the middle", "menu next to the logo"). "header_layout" =
  "logo-centered", "nav-centered" or "left" (for "logo on the left" use "nav-centered"
  unless they want the menu on the left too). Leave it null when it is not changed.
- reply: one or two friendly sentences to the owner saying exactly what you changed
  (or why not), in the owner's language. No markdown.

Answer with JSON only:
{{"kind": "layout|design|both|unsupported",
  "sections": [{{"type": "hero"}}, {{"type": "products", "count": 12, "title": "", "subtitle": ""}}],
  "texts": {{}},
  "design_request": "",
  "menu": null,
  "announcement": null,
  "header_layout": null,
  "reply": ""}}
"""


def _compact(value: Any, limit: int) -> str:
    text = json.dumps(value, ensure_ascii=False)
    return text if len(text) <= limit else text[:limit] + "…"


def edit_page(request: str, store_name: str, description: str, sections: List[Dict[str, Any]],
              texts: Dict[str, Any], categories: List[Dict[str, str]], product_count: int,
              menu: List[Dict[str, Any]] = None, menu_editable: bool = True,
              announcement: str = "", header_layout: str = "logo-centered") -> Dict[str, Any]:
    """Ask Claude for the change. Returns the parsed JSON answer (checked again in Rails)."""
    llm = get_claude_llm()
    menu_lines = "\n".join(
        f"- {m.get('label', '')} | {m.get('kind', '')} | {m.get('target', '')}" for m in (menu or [])[:12]
    ) or "(empty)"
    menu_note = ("" if menu_editable else
                 "NOTE: this menu was built in the store's admin page builder; you cannot change it here. "
                 "If the owner asks, say they can change it in Admin > Storefront > Header.\n")
    category_lines = "\n".join(f"- {c.get('name', '')} -> {c.get('permalink', '')}" for c in categories[:40]) or "(none)"
    section_lines = "\n".join(f"{i + 1}. {json.dumps(s, ensure_ascii=False)}" for i, s in enumerate(sections)) or "(empty)"
    prompt = PROMPT.format(
        store_name=store_name or "the store",
        description=(description or "")[:600],
        types=SECTION_TYPES.strip(),
        sections=section_lines,
        texts=_compact(texts, 4000),
        categories=category_lines,
        product_count=int(product_count or 0),
        menu=menu_lines,
        menu_note=menu_note,
        announcement=(announcement or "(hidden)")[:300],
        today=date.today().isoformat(),
        header_layout=header_layout or "logo-centered",
        request=(request or "")[:500],
    )
    message = llm._create_message(max_tokens=4000,
                                  messages=[{"role": "user", "content": prompt}])
    text = "".join(getattr(block, "text", "") or "" for block in message.content)
    answer = llm._parse_json(text)
    if not isinstance(answer, dict):
        raise ValueError("The page editor did not return an object")
    if not menu_editable:
        answer["menu"] = None
    logger.info(f"Page edit for '{store_name}': kind={answer.get('kind')} sections={len(answer.get('sections') or [])} "
                f"menu={'changed' if isinstance(answer.get('menu'), list) else 'same'} "
                f"top bar={'changed' if answer.get('announcement') is not None else 'same'}")
    return answer