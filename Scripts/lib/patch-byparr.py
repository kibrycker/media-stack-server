#!/usr/bin/env python3
"""Make Byparr run on Playwright Chromium on macOS.

Byparr v3.1.1 launches `InvisiblePlaywright`, but invisible_playwright only
publishes sealed engines for linux/x86_64 and win32/x86_64 — there is no
darwin engine, so the stock browser factory cannot start on this platform.
Everything else in Byparr (FlareSolverr API, challenge detection, click logic)
is engine-agnostic; only the construction in `src/utils.py` changes.

The patch is idempotent: running it twice is a no-op.
"""

from __future__ import annotations

import pathlib
import sys

MARKER = "async_playwright() as pw"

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


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: patch-byparr.py <byparr-app-dir>", file=sys.stderr)
        return 2

    path = pathlib.Path(sys.argv[1]) / "src" / "utils.py"
    if not path.is_file():
        print(f"error: {path} not found", file=sys.stderr)
        return 1

    text = path.read_text(encoding="utf-8")
    if MARKER in text:
        print("byparr: already patched for Chromium")
        return 0

    if OLD_IMPORT not in text:
        print("error: Byparr import block changed; review the patch", file=sys.stderr)
        return 1
    if OLD_BLOCK not in text:
        print("error: Byparr browser block changed; review the patch", file=sys.stderr)
        return 1

    text = text.replace(OLD_IMPORT, NEW_IMPORT, 1)
    text = text.replace(OLD_BLOCK, NEW_BLOCK, 1)
    path.write_text(text, encoding="utf-8")
    print("byparr: browser factory patched to Playwright Chromium")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
