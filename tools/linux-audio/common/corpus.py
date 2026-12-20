from __future__ import annotations

import json
import os
import pathlib
import re
import tempfile
import urllib.error
import urllib.request
from typing import Any

from common.files import sha256_file


# urlopen's timeout bounds each connect and each blocking read, not the whole transfer.
DOWNLOAD_TIMEOUT_SECONDS = 60
SHA256_RE = re.compile(r"[0-9a-f]{64}")


def require_path_element(value: object, label: str) -> str:
    """Accepts only a single plain path component (no separators, drives, or dot names)."""
    if not isinstance(value, str) or not value:
        raise ValueError(f"{label} is required")
    if value in (".", "..") or any(char in value for char in "/\\:\0"):
        raise ValueError(
            f"{label} must be a single path element without separators, "
            f"drive letters, or dot names: {value!r}"
        )
    return value


def require_real_directory(path: pathlib.Path, label: str) -> None:
    """Rejects an existing path that is not a real directory (a symlink is rejected)."""
    if os.path.lexists(path) and (path.is_symlink() or not path.is_dir()):
        raise ValueError(f"{label} must be a real directory, not a symlink or file: {path}")


def load_manifest(path: pathlib.Path) -> dict[str, Any]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError("manifest must be a JSON object")
    version = data.get("schema_version")
    if type(version) is not int or version != 1:
        raise ValueError("unsupported schema_version")
    require_path_element(data.get("id"), "manifest id")
    resources = data.get("resources")
    if not isinstance(resources, list):
        raise ValueError("resources must be a list")
    return data


def prepare_resource(
    resource: dict[str, Any],
    *,
    cache_root: pathlib.Path,
) -> pathlib.Path:
    expected = resource.get("sha256")
    if not isinstance(expected, str) or SHA256_RE.fullmatch(expected) is None:
        raise ValueError(
            "resource sha256 must be 64 lowercase hexadecimal characters"
        )

    url = resource.get("url")
    filename = resource.get("filename")
    if not isinstance(url, str) or not url:
        raise ValueError("resource url is required")
    filename = require_path_element(filename, "resource filename")

    cache_root.mkdir(parents=True, exist_ok=True)
    destination = cache_root / filename
    if os.path.lexists(destination):
        if destination.is_symlink() or not destination.is_file():
            raise ValueError(
                f"cached {destination} must be a regular file, not a symlink or directory"
            )
        cached = sha256_file(destination)
        if cached != expected:
            raise ValueError(
                f"cached {destination} has SHA-256 {cached}, "
                f"expected {expected}; inspect or remove it manually"
            )
        return destination

    fd, temp_name = tempfile.mkstemp(
        prefix=filename + ".",
        suffix=".download",
        dir=cache_root,
    )
    temp_path = pathlib.Path(temp_name)
    try:
        with os.fdopen(fd, "wb") as output:
            try:
                with urllib.request.urlopen(
                    url, timeout=DOWNLOAD_TIMEOUT_SECONDS
                ) as response:
                    while True:
                        chunk = response.read(1024 * 1024)
                        if not chunk:
                            break
                        output.write(chunk)
            except (TimeoutError, urllib.error.URLError) as error:
                # urlopen wraps a connect or header timeout in URLError(reason=TimeoutError).
                if isinstance(error, urllib.error.URLError) and not isinstance(
                    error.reason, TimeoutError
                ):
                    raise
                raise TimeoutError(
                    f"download of {resource.get('name', filename)} made no progress "
                    f"for {DOWNLOAD_TIMEOUT_SECONDS}s: {url}"
                ) from error
        actual = sha256_file(temp_path)
        if actual != expected:
            raise ValueError(
                f"SHA-256 mismatch for "
                f"{resource.get('name', filename)}: "
                f"expected {expected}, got {actual}"
            )
        temp_path.replace(destination)
        return destination
    except BaseException:
        temp_path.unlink(missing_ok=True)
        raise
