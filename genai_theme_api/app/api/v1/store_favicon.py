"""A store's favicon, drawn from the store's own colours as visitors see them.

    POST /api/v1/store-favicon  {"store_url": "https://x.tellora.store", "letter": "R", "colour": null}
    -> {"png": "<base64>", "background": "#c6ff00", "text": "#111111", "font": "...", "letter": "R", "source": "button"}

Called by the store app (StoreFavicon) when a store is made, when its design or colours change,
and when the owner asks for a favicon change in the builder chat.
"""
import threading

from fastapi import APIRouter, HTTPException
from typing import Optional

from pydantic import BaseModel

from app.services.site_capture import CaptureError
from app.services.store_favicon import store_favicon
from app.services.web_guard import UnsafeAddress

router = APIRouter()
_two_at_a_time = threading.BoundedSemaphore(2)


class StoreFaviconRequest(BaseModel):
    store_url: str
    letter: str
    colour: Optional[str] = None


@router.post("/store-favicon")
def make_store_favicon(request: StoreFaviconRequest):
    with _two_at_a_time:
        try:
            return store_favicon(request.store_url, request.letter, request.colour)
        except (CaptureError, UnsafeAddress) as e:
            raise HTTPException(status_code=422, detail={"error": {"code": "FAVICON_FAILED", "message": str(e)}})
