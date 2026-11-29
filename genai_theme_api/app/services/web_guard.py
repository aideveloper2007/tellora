"""Checks that a web address is safe for the server to open.

The design service opens addresses that store owners type in, so it must never be
pointed at the server's own network (localhost, the Docker network, the cloud's
metadata address). Every address, and every file a page loads, is checked here.
"""
import ipaddress
import os
import socket
from functools import lru_cache
from urllib.parse import urlsplit


class UnsafeAddress(ValueError):
    pass


@lru_cache(maxsize=2048)
def _host_is_public(host: str) -> bool:
    try:
        infos = socket.getaddrinfo(host, None)
    except socket.gaierror:
        return False
    for info in infos:
        ip = ipaddress.ip_address(info[4][0])
        if (ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_multicast
                or ip.is_reserved or ip.is_unspecified):
            return False
    return True


# Only for the local test (python -m app.services.site_capture); never set in a server .env
ALLOW_LOCAL = os.environ.get("CAPTURE_ALLOW_LOCAL") == "1"


def is_public_url(url: str) -> bool:
    parts = urlsplit(url)
    if ALLOW_LOCAL and parts.scheme in ("http", "https") and parts.hostname:
        return True
    if parts.scheme not in ("http", "https") or not parts.hostname:
        return False
    return _host_is_public(parts.hostname.lower())


def check_url(url: str) -> str:
    """Returns the cleaned address, or raises UnsafeAddress with a message for the owner."""
    url = (url or "").strip()
    if url and "://" not in url:
        url = "https://" + url
    parts = urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise UnsafeAddress("Enter your store's web address, for example https://yourstore.com")
    if not is_public_url(url):
        raise UnsafeAddress("That address cannot be reached from the internet")
    return url
