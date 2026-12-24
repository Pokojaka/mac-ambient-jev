import json
import pathlib
import wave

import pytest

from common.evaluation_set import load_evaluation_set, prepare_item
from evaluation_helpers import make_wav, recording, sha256, write_set


PUBLIC_SET = pathlib.Path(__file__).resolve().parents[2] / "corpora/evaluation-public-v1.json"


def prepare_only_item(manifest, tmp_path):
    (item,) = load_evaluation_set(manifest).items
    return prepare_item(item, cache_root=tmp_path / "cache", output_root=tmp_path / "out")


def test_csj_item_downloads_and_builds_the_reference(tmp_path):
    audio = make_wav(tmp_path / "source.wav")
    transcript = tmp_path / "source.txt"
    transcript.write_text(
        "0001 00000.000-00001.000 L:\n"
        "質問です & シツモンデス\n"
        "(F あの) & (F アノ)\n"
        "0002 00001.600-00002.000 L:<笑>\n",
        encoding="utf-8",
    )
    manifest = write_set(tmp_path / "set.json", [{
        "id": "csj",
        "source": "csj",
        "audio": {"url": audio.as_uri(), "filename": "a.wav", "sha256": sha256(audio)},
        "transcript": {
            "url": transcript.as_uri(), "filename": "a.txt", "sha256": sha256(transcript),
        },
    }])

    prepared = prepare_only_item(manifest, tmp_path)

    with wave.open(str(prepared.audio), "rb") as wav:
        assert (wav.getframerate(), wav.getnchannels()) == (16_000, 1)
    assert prepared.reference.read_text(encoding="utf-8") == "質問です(F あの)\n"
    assert prepared.corpus == {"audio": sha256(audio), "reference": sha256(prepared.reference)}


def test_voicevox_item_uses_the_script_as_reference(tmp_path):
    audio = make_wav(tmp_path / "script.wav")
    (tmp_path / "script.json").write_text(json.dumps({
        "schema_version": 1,
        "utterances": [{"id": "a", "text": "一つ目。"}, {"id": "b", "text": "二つ目。"}],
    }), encoding="utf-8")
    manifest = write_set(tmp_path / "set.json", [{
        "id": "voicevox", "source": "voicevox", "script": "script.json",
        "audio": {"path": "script.wav", "sha256": sha256(audio)},
    }])

    prepared = prepare_only_item(manifest, tmp_path)

    assert prepared.reference.read_text(encoding="utf-8") == "一つ目。二つ目。\n"


def test_recording_with_a_changed_reference_is_refused(tmp_path):
    manifest = write_set(tmp_path / "set.json", [recording(tmp_path, "lecture")])
    (tmp_path / "lecture.txt").write_text("書き換え\n", encoding="utf-8")

    with pytest.raises(ValueError, match="lecture.txt has SHA-256"):
        prepare_only_item(manifest, tmp_path)


@pytest.mark.parametrize("overrides, message", [
    ({"schema_version": True}, "schema_version"),
    ({"schema_version": 2}, "schema_version"),
    ({"id": "../escape"}, "evaluation set id"),
    ({"items": []}, "nonempty list"),
    ({"extra": 1}, "keys must be"),
])
def test_invalid_sets_are_refused(tmp_path, overrides, message):
    manifest = write_set(tmp_path / "set.json", **{"items": [recording(tmp_path, "a")], **overrides})
    with pytest.raises(ValueError, match=message):
        load_evaluation_set(manifest)


@pytest.mark.parametrize("change, message", [
    ({"source": "podcast"}, "source must be one of"),
    ({"id": "a/b"}, "item id"),
    ({"reference_method": ""}, "reference_method"),
    ({"audio": {"path": "a.wav", "sha256": "A" * 64}}, "audio.sha256"),
    ({"language": "ja"}, "keys must be"),
])
def test_invalid_items_are_refused(tmp_path, change, message):
    manifest = write_set(tmp_path / "set.json", [{**recording(tmp_path, "a"), **change}])
    with pytest.raises(ValueError, match=message):
        load_evaluation_set(manifest)


def test_duplicate_item_ids_are_refused(tmp_path):
    item = recording(tmp_path, "a")
    with pytest.raises(ValueError, match="unique"):
        load_evaluation_set(write_set(tmp_path / "set.json", [item, item]))


def test_committed_public_set_is_valid_and_its_voicevox_audio_matches_the_lock(tmp_path):
    public = load_evaluation_set(PUBLIC_SET)
    (voicevox,) = [item for item in public.items if item.id == "voicevox-core"]
    prepared = prepare_item(voicevox, cache_root=tmp_path, output_root=tmp_path / "out")
    assert prepared.reference.read_text(encoding="utf-8").startswith("今日は音声認識の動作")
