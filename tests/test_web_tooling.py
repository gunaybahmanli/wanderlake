"""The Playwright Docker image of make web-e2e follows the installed @playwright/test."""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def test_playwright_image_follows_the_lock_file() -> None:
    makefile = (ROOT / "Makefile").read_text()
    assert not re.search(r"playwright:v\d", makefile)  # no hard-coded tag
    lock = json.loads((ROOT / "web/package-lock.json").read_text())
    version = lock["packages"]["node_modules/@playwright/test"]["version"]
    dry_run = subprocess.run(
        ["make", "-n", "web-e2e"], cwd=ROOT, capture_output=True, text=True, check=True
    ).stdout
    assert f"mcr.microsoft.com/playwright:v{version}-noble" in dry_run
