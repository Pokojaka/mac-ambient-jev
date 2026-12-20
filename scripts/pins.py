"""scripts/pins.json（版数・commit・SHA-256 の唯一の宣言元）を読む（stdlib のみ）。"""
from __future__ import annotations

import json
from pathlib import Path
from typing import Any

PINS_PATH = Path(__file__).resolve().parent / "pins.json"


def load() -> dict[str, Any]:
    return json.loads(PINS_PATH.read_text(encoding="utf-8"))
