#!/usr/bin/env python3
"""Make Byparr run on Playwright Chromium on macOS and add solver limits.

Byparr v3.1.1 launches `InvisiblePlaywright`, but invisible_playwright only
publishes sealed engines for linux/x86_64 and win32/x86_64 — there is no
darwin engine, so the stock browser factory cannot start on this platform.
Everything else in Byparr (FlareSolverr API, challenge detection, click logic)
is engine-agnostic; only the construction in `src/utils.py` changes.

The script also adds the small amount of functionality the app promises on top
of the upstream API:

* concurrent requests are bounded and extra requests wait in a bounded queue;
* a hard request timeout caps a browser session;
* Chromium renderer memory and process count are capped;
* `POST /v1/cookies` stores cookies obtained by the manual WKWebView fallback,
  so the next Prowlarr request reuses the solved session.

Every step is idempotent: running it twice is a no-op.
"""

from __future__ import annotations

import pathlib
import sys

MARKER = "async_playwright() as pw"
LIMITS_MARKER = "MediaStack solver limits"
MANUAL_MARKER = "MediaStack manual cookies"

OLD_IMPORT = "from invisible_playwright.async_api import InvisiblePlaywright"
NEW_IMPORT = "from playwright.async_api import async_playwright"

OLD_BLOCK = '''    async with InvisiblePlaywright(
        headless=True,
        proxy=proxy_config,
        humanize=True,
        locale=locale,
        timezone=timezone,
        extra_prefs={
            "devtools.jsonview.enabled": False,
            "browser.tabs.remote.useCrossOriginOpenerPolicy": False,
            "browser.tabs.remote.useCrossOriginEmbedderPolicy": False,
            "dom.security.https_first": False,
        },
    ) as browser_raw:
        # InvisiblePlaywright yields a Browser instance
        browser = cast("Browser", browser_raw)
        context = await browser.new_context()
        page = await context.new_page()
        yield BrowserDepClass(page, context)
'''

NEW_BLOCK = '''    launch_options: dict[str, object] = {"headless": True}
    if proxy_config:
        launch_options["proxy"] = proxy_config
    # MediaStack solver limits: keep a single renderer and a bounded JS heap so
    # a heavy challenge cannot take memory away from Jellyfin or the *arr apps.
    heap_mb = max(64, MAX_MEMORY_MB // 4)
    launch_options["args"] = [
        f"--js-flags=--max-old-space-size={heap_mb}",
        "--renderer-process-limit=1",
    ]
    async with async_playwright() as pw:
        browser = await pw.chromium.launch(**launch_options)
        context_options: dict[str, object] = {}
        if locale and locale != "auto":
            context_options["locale"] = locale
        if timezone:
            context_options["timezone_id"] = timezone
        context = await browser.new_context(**context_options)
        page = await context.new_page()
        try:
            yield BrowserDepClass(page, context)
        finally:
            await context.close()
            await browser.close()
'''

CONSTS_SNIPPET = '''    browser_locale: str | None = None
    browser_timezone: str | None = None
'''

CONSTS_WITH_LIMITS = '''    browser_locale: str | None = None
    browser_timezone: str | None = None

    # MediaStack solver limits. All values are overridable through the
    # environment, which is how the app passes SolverLimits to the process.
    max_concurrency: int = 2
    request_timeout_seconds: int = 120
    session_idle_seconds: int = 90
    max_memory_mb: int = 1024
    queue_timeout_seconds: int = 30
'''

CONSTS_EXPORTS = '''BROWSER_TIMEZONE = settings.browser_timezone
'''

CONSTS_EXPORTS_WITH_LIMITS = '''BROWSER_TIMEZONE = settings.browser_timezone

MAX_CONCURRENCY = max(1, settings.max_concurrency)
REQUEST_TIMEOUT_SECONDS = max(5, settings.request_timeout_seconds)
SESSION_IDLE_SECONDS = max(10, settings.session_idle_seconds)
MAX_MEMORY_MB = max(128, settings.max_memory_mb)
QUEUE_TIMEOUT_SECONDS = max(1, settings.queue_timeout_seconds)
'''

UTILS_IMPORT = '''from src.consts import (
    BROWSER_LOCALE,
    BROWSER_TIMEZONE,
    LOG_LEVEL,
    PROXY_PASSWORD,
    PROXY_SERVER,
    PROXY_USERNAME,
)
'''

UTILS_IMPORT_WITH_LIMITS = '''from src.consts import (
    BROWSER_LOCALE,
    BROWSER_TIMEZONE,
    LOG_LEVEL,
    MAX_MEMORY_MB,
    PROXY_PASSWORD,
    PROXY_SERVER,
    PROXY_USERNAME,
)
'''

ENDPOINTS_IMPORT_ANCHOR = '''from src.challenge import challenge_present, solve_challenge
from src.content import build_response_content
'''

ENDPOINTS_IMPORT_WITH_MANUAL = '''from src.challenge import challenge_present, solve_challenge
from src.consts import REQUEST_TIMEOUT_SECONDS
from src.content import build_response_content
from src.manual_cookies import (
    ManualCookieRequest,
    clear_manual_sessions,
    get_manual_session,
    list_manual_sessions,
    store_manual_session,
)
'''

REQUEST_ANCHOR = '''    request.url = request.url.replace('"', "").strip()

    await setup_routes(request, dep)
'''

REQUEST_WITH_MANUAL = '''    request.url = request.url.replace('"', "").strip()
    # MediaStack solver limits: a browser session never outlives this cap.
    request.max_timeout = min(request.max_timeout, REQUEST_TIMEOUT_SECONDS)

    await setup_routes(request, dep)

    # MediaStack manual cookies: cookies solved in the hidden WKWebView are
    # injected before navigation so the target sees an already verified session.
    manual = get_manual_session(request.url)
    if manual is not None:
        if manual["cookies"]:
            await dep.context.add_cookies(manual["cookies"])
        if manual.get("userAgent"):
            await dep.page.set_extra_http_headers(
                {"User-Agent": manual["userAgent"]}
            )
'''

MANUAL_ENDPOINTS = '''

@router.post("/v1/cookies")
async def store_cookies(request: ManualCookieRequest) -> dict[str, object]:
    """Store cookies from the manual WKWebView challenge."""
    stored = store_manual_session(request)
    return {"status": "ok", "message": "Cookies stored", "host": stored}


@router.get("/v1/cookies")
async def read_cookies() -> dict[str, object]:
    """Report which hosts currently have manual cookies."""
    return {"status": "ok", "sessions": list_manual_sessions()}


@router.delete("/v1/cookies")
async def delete_cookies() -> dict[str, object]:
    """Forget every manual cookie session."""
    clear_manual_sessions()
    return {"status": "ok", "message": "Cookies cleared"}


'''

ENDPOINTS_ANCHOR = '''async def setup_routes(request: LinkRequest, dep: BrowserDep) -> None:
'''

LIMITS_MODULE = '''"""Concurrency and queue limits for the MediaStack solver facade.

Byparr starts one browser per request. Without a limit, a burst of Prowlarr
requests could start many Chromium instances at once. The middleware queues
`POST /v1` requests up to a configured timeout and then returns a structured
error instead of letting the machine run out of memory.
"""

from __future__ import annotations

import asyncio

from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.middleware.base import BaseHTTPMiddleware

from src.consts import MAX_CONCURRENCY, QUEUE_TIMEOUT_SECONDS


class ConcurrencyLimitMiddleware(BaseHTTPMiddleware):
    def __init__(self, app) -> None:  # noqa: ANN001
        super().__init__(app)
        self._slots = asyncio.Semaphore(MAX_CONCURRENCY)
        self._queue_timeout = QUEUE_TIMEOUT_SECONDS

    async def dispatch(self, request: Request, call_next):  # noqa: ANN001, ANN201
        if request.url.path != "/v1" or request.method != "POST":
            return await call_next(request)
        try:
            await asyncio.wait_for(self._slots.acquire(), timeout=self._queue_timeout)
        except asyncio.TimeoutError:
            return JSONResponse(
                status_code=429,
                content={
                    "status": "error",
                    "message": "Solver queue is full, retry later",
                    "error": {"type": "queue_full"},
                },
            )
        try:
            return await call_next(request)
        finally:
            self._slots.release()
'''

MANUAL_MODULE = '''"""In-memory cookies produced by the manual WKWebView challenge.

The automatic engine can fail on a hard challenge. The app then lets the user
solve it in a hidden WKWebView and posts the resulting cookies here. The next
`POST /v1` request for a matching host gets those cookies and user agent, so the
solver can continue without a second interactive step. Sessions expire after
`SESSION_IDLE_SECONDS` of inactivity.
"""

from __future__ import annotations

import threading
import time
from urllib.parse import urlsplit

from pydantic import BaseModel, ConfigDict
from pydantic.alias_generators import to_camel

from src.consts import SESSION_IDLE_SECONDS


class ManualCookie(BaseModel):
    model_config = ConfigDict(alias_generator=to_camel, populate_by_name=True)

    name: str
    value: str
    domain: str
    path: str = "/"
    expires: float | None = None
    http_only: bool | None = None
    secure: bool | None = None
    same_site: str | None = None


class ManualCookieRequest(BaseModel):
    model_config = ConfigDict(alias_generator=to_camel, populate_by_name=True)

    url: str
    user_agent: str = ""
    cookies: list[ManualCookie]


_lock = threading.Lock()
_sessions: dict[str, dict[str, object]] = {}
_next_expiry_check = 0.0


def _host(url: str) -> str:
    return (urlsplit(url).hostname or "").lower()


def _prune(now: float) -> None:
    expired = [
        host
        for host, session in _sessions.items()
        if now - float(session.get("updatedAt", 0)) > SESSION_IDLE_SECONDS
    ]
    for host in expired:
        _sessions.pop(host, None)


def store_manual_session(request: ManualCookieRequest) -> str:
    host = _host(request.url)
    if not host:
        raise ValueError("url has no host")
    cookies = [
        cookie.model_dump(by_alias=True, exclude_none=True)
        for cookie in request.cookies
        if cookie.name and cookie.domain
    ]
    with _lock:
        now = time.time()
        _prune(now)
        _sessions[host] = {
            "host": host,
            "userAgent": request.user_agent,
            "cookies": cookies,
            "updatedAt": now,
        }
    return host


def get_manual_session(url: str) -> dict[str, object] | None:
    host = _host(url)
    if not host:
        return None
    with _lock:
        now = time.time()
        _prune(now)
        for candidate, session in list(_sessions.items()):
            if host == candidate or host.endswith("." + candidate):
                _sessions[candidate]["updatedAt"] = now
                return dict(session)
    return None


def list_manual_sessions() -> list[dict[str, object]]:
    with _lock:
        _prune(time.time())
        return [
            {
                "host": session["host"],
                "userAgent": session.get("userAgent", ""),
                "cookieCount": len(session.get("cookies", [])),
                "updatedAt": session.get("updatedAt", 0),
            }
            for session in _sessions.values()
        ]


def clear_manual_sessions() -> None:
    with _lock:
        _sessions.clear()
'''

MAIN_IMPORT_ANCHOR = '''from src.endpoints import router
from src.middlewares import LogRequest
'''

MAIN_IMPORT_WITH_LIMITS = '''from src.endpoints import router
from src.limits import ConcurrencyLimitMiddleware
from src.middlewares import LogRequest
'''

MAIN_MIDDLEWARE_ANCHOR = '''app.add_middleware(GZipMiddleware)
app.add_middleware(LogRequest)
'''

MAIN_MIDDLEWARE_WITH_LIMITS = '''app.add_middleware(GZipMiddleware)
app.add_middleware(ConcurrencyLimitMiddleware)
app.add_middleware(LogRequest)
'''


def patch_browser_factory(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    if MARKER in text:
        return False
    if OLD_IMPORT not in text:
        raise SystemExit("error: Byparr import block changed; review the patch")
    if OLD_BLOCK not in text:
        raise SystemExit("error: Byparr browser block changed; review the patch")
    text = text.replace(OLD_IMPORT, NEW_IMPORT, 1)
    text = text.replace(OLD_BLOCK, NEW_BLOCK, 1)
    path.write_text(text, encoding="utf-8")
    return True


def patch_consts(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    if LIMITS_MARKER in text:
        return False
    if CONSTS_SNIPPET not in text or CONSTS_EXPORTS not in text:
        raise SystemExit("error: Byparr src/consts.py changed; review the limits patch")
    text = text.replace(CONSTS_SNIPPET, CONSTS_WITH_LIMITS, 1)
    text = text.replace(CONSTS_EXPORTS, CONSTS_EXPORTS_WITH_LIMITS, 1)
    text = text.replace(
        "class Settings(BaseSettings):",
        "# MediaStack solver limits are read through pydantic-settings.\nclass Settings(BaseSettings):",
        1,
    )
    path.write_text(text, encoding="utf-8")
    return True


def patch_utils(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    if "MAX_MEMORY_MB" in text:
        return False
    if UTILS_IMPORT not in text:
        raise SystemExit(
            "error: Byparr src/utils.py imports changed; run the browser patch first"
        )
    text = text.replace(UTILS_IMPORT, UTILS_IMPORT_WITH_LIMITS, 1)
    path.write_text(text, encoding="utf-8")
    return True


def patch_endpoints(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    if MANUAL_MARKER in text:
        return False
    if ENDPOINTS_IMPORT_ANCHOR not in text or REQUEST_ANCHOR not in text:
        raise SystemExit("error: Byparr src/endpoints.py changed; review the patch")
    text = text.replace(ENDPOINTS_IMPORT_ANCHOR, ENDPOINTS_IMPORT_WITH_MANUAL, 1)
    text = text.replace(REQUEST_ANCHOR, REQUEST_WITH_MANUAL, 1)
    text = text.replace(ENDPOINTS_ANCHOR, MANUAL_ENDPOINTS + ENDPOINTS_ANCHOR, 1)
    text = text.replace(
        '@router.post("/v1")',
        '# MediaStack manual cookies: see src/manual_cookies.py\n@router.post("/v1")',
        1,
    )
    path.write_text(text, encoding="utf-8")
    return True


def patch_main(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    if "ConcurrencyLimitMiddleware" in text:
        return False
    if MAIN_IMPORT_ANCHOR not in text or MAIN_MIDDLEWARE_ANCHOR not in text:
        raise SystemExit("error: Byparr main.py changed; review the patch")
    text = text.replace(MAIN_IMPORT_ANCHOR, MAIN_IMPORT_WITH_LIMITS, 1)
    text = text.replace(MAIN_MIDDLEWARE_ANCHOR, MAIN_MIDDLEWARE_WITH_LIMITS, 1)
    path.write_text(text, encoding="utf-8")
    return True


def write_module(path: pathlib.Path, content: str) -> bool:
    if path.exists() and path.read_text(encoding="utf-8") == content:
        return False
    path.write_text(content, encoding="utf-8")
    return True


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: patch-byparr.py <byparr-app-dir>", file=sys.stderr)
        return 2

    app = pathlib.Path(sys.argv[1])
    utils = app / "src" / "utils.py"
    if not utils.is_file():
        print(f"error: {utils} not found", file=sys.stderr)
        return 1

    changed = []
    if patch_browser_factory(utils):
        changed.append("browser factory")
    if patch_consts(app / "src" / "consts.py"):
        changed.append("limits")
    if patch_utils(utils):
        changed.append("memory cap")
    if write_module(app / "src" / "limits.py", LIMITS_MODULE):
        changed.append("queue middleware")
    if write_module(app / "src" / "manual_cookies.py", MANUAL_MODULE):
        changed.append("manual cookies")
    if patch_endpoints(app / "src" / "endpoints.py"):
        changed.append("cookie endpoint")
    if patch_main(app / "main.py"):
        changed.append("middleware registration")

    if changed:
        print("byparr: patched " + ", ".join(changed))
    else:
        print("byparr: already patched for Chromium and MediaStack solver limits")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
