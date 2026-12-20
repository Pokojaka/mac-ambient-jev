import hashlib
import json
import os
import urllib.error
import urllib.request

import pytest

from common.corpus import DOWNLOAD_TIMEOUT_SECONDS, load_manifest, prepare_resource


def test_manifest_rejects_unknown_schema(tmp_path):
    path = tmp_path / "manifest.json"
    path.write_text(
        json.dumps({
            "schema_version": 2,
            "id": "bad",
            "resources": [],
        }),
        encoding="utf-8",
    )

    with pytest.raises(ValueError, match="schema_version"):
        load_manifest(path)


def test_prepare_resource_accepts_verified_cache(tmp_path):
    payload = b"fixture-data"
    digest = hashlib.sha256(payload).hexdigest()
    cache = tmp_path / "cache"
    cache.mkdir()
    destination = cache / "fixture.bin"
    destination.write_bytes(payload)

    result = prepare_resource(
        {
            "url": "unused",
            "filename": "fixture.bin",
            "sha256": digest,
        },
        cache_root=cache,
    )

    assert result == destination
    assert result.read_bytes() == payload


def test_prepare_resource_requires_locked_sha256(tmp_path):
    with pytest.raises(ValueError, match="sha256"):
        prepare_resource(
            {
                "url": "unused",
                "filename": "fixture.bin",
            },
            cache_root=tmp_path / "cache",
        )


def test_prepare_resource_rejects_cached_file_with_wrong_hash(tmp_path):
    cache = tmp_path / "cache"
    cache.mkdir()
    destination = cache / "fixture.bin"
    destination.write_bytes(b"tampered")

    with pytest.raises(ValueError, match="SHA-256"):
        prepare_resource(
            {
                "url": "unused",
                "filename": "fixture.bin",
                "sha256": hashlib.sha256(b"original").hexdigest(),
            },
            cache_root=cache,
        )
    assert destination.read_bytes() == b"tampered"


def _resource(**overrides):
    resource = {
        "url": "http://127.0.0.1:1/unused",
        "filename": "sample.bin",
        "sha256": "0" * 64,
    }
    resource.update(overrides)
    return resource


def _open_fd_count():
    fd_dir = "/dev/fd" if os.path.isdir("/dev/fd") else "/proc/self/fd"
    return len(os.listdir(fd_dir))


def test_prepare_resource_closes_fd_when_urlopen_fails(tmp_path, monkeypatch):
    def failing_urlopen(url, timeout):
        raise urllib.error.URLError("simulated network failure")

    monkeypatch.setattr(urllib.request, "urlopen", failing_urlopen)
    before = _open_fd_count()
    with pytest.raises(urllib.error.URLError):
        prepare_resource(_resource(), cache_root=tmp_path / "cache")
    assert _open_fd_count() == before
    assert list((tmp_path / "cache").iterdir()) == []


@pytest.mark.parametrize(
    "filename",
    ["../outside.bin", "a/b.bin", "a\\b.bin", "/abs.bin", "C:x.bin", ".", "..", "", "x\0y"],
)
def test_prepare_resource_rejects_unsafe_filename(tmp_path, filename):
    with pytest.raises(ValueError, match="filename"):
        prepare_resource(_resource(filename=filename), cache_root=tmp_path / "cache")


def test_prepare_resource_rejects_symlinked_cache_entry(tmp_path):
    payload = b"outside-secret"
    outside = tmp_path / "outside.bin"
    outside.write_bytes(payload)
    cache = tmp_path / "cache"
    cache.mkdir()
    (cache / "sample.bin").symlink_to(outside)
    with pytest.raises(ValueError, match="regular file"):
        prepare_resource(
            _resource(sha256=hashlib.sha256(payload).hexdigest()),
            cache_root=cache,
        )


@pytest.mark.parametrize(
    "sha256",
    ["+" + "0" * 63, "0" * 63 + "_", " " + "0" * 63, "A" * 64, "0" * 63],
)
def test_prepare_resource_rejects_non_canonical_sha256(tmp_path, sha256):
    with pytest.raises(ValueError, match="sha256"):
        prepare_resource(_resource(sha256=sha256), cache_root=tmp_path / "cache")


@pytest.mark.parametrize("version", [True, 1.0, "1", None])
def test_manifest_rejects_non_int_schema_version(tmp_path, version):
    path = tmp_path / "manifest.json"
    path.write_text(
        json.dumps({"schema_version": version, "id": "ok", "resources": []}),
        encoding="utf-8",
    )
    with pytest.raises(ValueError, match="schema_version"):
        load_manifest(path)


def test_manifest_rejects_non_object_root(tmp_path):
    path = tmp_path / "manifest.json"
    path.write_text("[]", encoding="utf-8")
    with pytest.raises(ValueError, match="JSON object"):
        load_manifest(path)


@pytest.mark.parametrize("manifest_id", ["../escape", "a/b", "/abs", "..", "."])
def test_manifest_rejects_unsafe_id(tmp_path, manifest_id):
    path = tmp_path / "manifest.json"
    path.write_text(
        json.dumps({"schema_version": 1, "id": manifest_id, "resources": []}),
        encoding="utf-8",
    )
    with pytest.raises(ValueError, match="manifest id"):
        load_manifest(path)


def test_prepare_resource_gives_urlopen_a_timeout(tmp_path, monkeypatch):
    seen = {}

    def fake_urlopen(url, timeout=None):
        seen["timeout"] = timeout
        raise TimeoutError("simulated stall")

    monkeypatch.setattr(urllib.request, "urlopen", fake_urlopen)
    with pytest.raises(TimeoutError, match="made no progress"):
        prepare_resource(_resource(), cache_root=tmp_path / "cache")
    assert seen["timeout"] == DOWNLOAD_TIMEOUT_SECONDS
    assert list((tmp_path / "cache").iterdir()) == []


def test_prepare_resource_turns_a_connect_timeout_into_timeout_error(tmp_path, monkeypatch):
    def fake_urlopen(url, timeout=None):
        raise urllib.error.URLError(TimeoutError("timed out"))

    monkeypatch.setattr(urllib.request, "urlopen", fake_urlopen)
    with pytest.raises(TimeoutError, match="made no progress"):
        prepare_resource(_resource(), cache_root=tmp_path / "cache")
    assert list((tmp_path / "cache").iterdir()) == []


def test_prepare_resource_keeps_other_url_errors(tmp_path, monkeypatch):
    def fake_urlopen(url, timeout=None):
        raise urllib.error.URLError("name resolution failed")

    monkeypatch.setattr(urllib.request, "urlopen", fake_urlopen)
    with pytest.raises(urllib.error.URLError, match="name resolution failed"):
        prepare_resource(_resource(), cache_root=tmp_path / "cache")
