"""Checks a finished store against the live site it was copied from ("Move my store").

    POST /api/v1/store-check  {"live_url": "https://theirstore.com", "store_url": "https://x.tellora.store"}
    -> {"report": {...}, "report_text": "...", "missing_files": [...]}

Called by the store app (StoreCheckJob) after the store is made. One check at a time: each opens
a browser and both sites at four screen widths.
"""
import threading

from fastapi import APIRouter, HTTPException
from pydantic import BaseModel

from app.services.site_capture import CaptureError, check_store
from app.services.web_guard import UnsafeAddress

router = APIRouter()
_one_at_a_time = threading.Lock()


class StoreCheckRequest(BaseModel):
    live_url: str
    store_url: str


@router.post("/store-check")
def store_check(request: StoreCheckRequest):
    with _one_at_a_time:
        try:
            return check_store(request.live_url, request.store_url)
        except (CaptureError, UnsafeAddress) as e:
            raise HTTPException(status_code=422, detail={"error": {"code": "STORE_CHECK_FAILED", "message": str(e)}})
