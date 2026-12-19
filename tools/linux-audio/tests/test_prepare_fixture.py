import hashlib
import json
import wave

import pytest

from prepare_fixture import prepare_fixture


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def make_wav(path):
    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(2)
        wav.setsampwidth(2)
        wav.setframerate(8_000)
        wav.writeframes(b"\x00\x00\x00\x00" * 800)


def test_prepare_csj_fixture_end_to_end(tmp_path):
    source = tmp_path / "source"
    source.mkdir()
    audio = source / "audio.wav"
    make_wav(audio)
    transcript = source / "transcript.txt"
    transcript.write_text(
        "0001 00000.000-00001.000 L:\n"
        "質問です & シツモンデス\n"
        "(F あの) & (F アノ)\n"
        "0002 00000.500-00001.500 R:\n"
        "(F うん) & (F <VN>)\n"
        "回答です & カイトーデス\n"
        "0003 00001.600-00002.000 L:<笑>\n",
        encoding="utf-8",
    )

    manifest = tmp_path / "manifest.json"
    manifest.write_text(
        json.dumps({
            "schema_version": 1,
            "id": "csj-local",
            "resources": [
                {
                    "name": "audio",
                    "role": "audio",
                    "url": audio.as_uri(),
                    "filename": "audio.wav",
                    "sha256": sha256(audio),
                },
                {
                    "name": "transcript",
                    "role": "csj-transcript",
                    "url": transcript.as_uri(),
                    "filename": "transcript.txt",
                    "sha256": sha256(transcript),
                },
            ],
        }),
        encoding="utf-8",
    )

    result = prepare_fixture(
        manifest,
        cache_root=tmp_path / "cache",
        output_root=tmp_path / "out",
    )
    fixture = tmp_path / "out" / "csj-local"

    with wave.open(str(fixture / "audio.wav"), "rb") as wav:
        assert wav.getframerate() == 16_000
        assert wav.getnchannels() == 1

    assert (fixture / "reference.txt").read_text(encoding="utf-8") == (
        "質問です(F あの)(F うん)回答です\n"
    )
    assert result["files"] == {"audio": "audio.wav", "reference": "reference.txt"}
    assert json.loads((fixture / "fixture.json").read_text(encoding="utf-8")) == result


def write_manifest(tmp_path, resources):
    manifest = tmp_path / "manifest.json"
    manifest.write_text(
        json.dumps({
            "schema_version": 1,
            "id": "csj-local",
            "resources": resources,
        }),
        encoding="utf-8",
    )
    return manifest


def resource(path, role):
    return {
        "name": role,
        "role": role,
        "url": path.as_uri(),
        "filename": path.name,
        "sha256": sha256(path),
    }


def test_prepare_fixture_rejects_unknown_role(tmp_path):
    audio = tmp_path / "audio.wav"
    make_wav(audio)
    notes = tmp_path / "notes.txt"
    notes.write_text("x", encoding="utf-8")
    manifest = write_manifest(
        tmp_path,
        [resource(audio, "audio"), resource(notes, "notes")],
    )

    with pytest.raises(ValueError, match="role"):
        prepare_fixture(
            manifest,
            cache_root=tmp_path / "cache",
            output_root=tmp_path / "out",
        )


def test_prepare_fixture_requires_transcript(tmp_path):
    audio = tmp_path / "audio.wav"
    make_wav(audio)
    manifest = write_manifest(tmp_path, [resource(audio, "audio")])

    with pytest.raises(ValueError, match="csj-transcript"):
        prepare_fixture(
            manifest,
            cache_root=tmp_path / "cache",
            output_root=tmp_path / "out",
        )


def test_prepare_fixture_rejects_manifest_id_traversal(tmp_path):
    audio = tmp_path / "audio.wav"
    make_wav(audio)
    transcript = tmp_path / "transcript.txt"
    transcript.write_text("0001 00000.000-00001.000 L:\nあ & ア\n", encoding="utf-8")
    manifest = write_manifest(
        tmp_path,
        [resource(audio, "audio"), resource(transcript, "csj-transcript")],
    )
    data = json.loads(manifest.read_text(encoding="utf-8"))
    data["id"] = "../escape"
    manifest.write_text(json.dumps(data), encoding="utf-8")

    with pytest.raises(ValueError, match="manifest id"):
        prepare_fixture(
            manifest,
            cache_root=tmp_path / "cache",
            output_root=tmp_path / "out",
        )
    assert not (tmp_path / "escape").exists()


def test_prepare_fixture_rejects_symlinked_output_directory(tmp_path):
    audio = tmp_path / "audio.wav"
    make_wav(audio)
    transcript = tmp_path / "transcript.txt"
    transcript.write_text("0001 00000.000-00001.000 L:\nあ & ア\n", encoding="utf-8")
    manifest = write_manifest(
        tmp_path,
        [resource(audio, "audio"), resource(transcript, "csj-transcript")],
    )
    data = json.loads(manifest.read_text(encoding="utf-8"))
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()
    output_root = tmp_path / "out"
    output_root.mkdir()
    (output_root / data["id"]).symlink_to(elsewhere, target_is_directory=True)

    with pytest.raises(ValueError, match="real directory"):
        prepare_fixture(
            manifest,
            cache_root=tmp_path / "cache",
            output_root=output_root,
        )
    assert list(elsewhere.iterdir()) == []
