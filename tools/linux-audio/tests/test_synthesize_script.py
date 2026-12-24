import json
import wave

import synthesize_script
from evaluation_helpers import make_wav


def test_utterances_are_joined_in_script_order_with_one_second_of_silence(tmp_path, monkeypatch):
    script = tmp_path / "script.json"
    script.write_text(json.dumps({
        "schema_version": 1,
        "utterances": [{"id": "a", "text": "一つ目。"}, {"id": "b", "text": "二つ目。"}],
    }), encoding="utf-8")
    spoken = []

    def synthesize(*, base_url, text, style_id, output):
        spoken.append((text, style_id))
        make_wav(output, frames=8_000)

    monkeypatch.setattr(synthesize_script, "synthesize", synthesize)
    output = tmp_path / "script.wav"
    synthesize_script.synthesize_script(
        script, base_url="http://unused", style_id=3, output=output
    )

    assert spoken == [("一つ目。", 3), ("二つ目。", 3)]
    with wave.open(str(output), "rb") as wav:
        assert (wav.getframerate(), wav.getnchannels(), wav.getnframes()) == (16_000, 1, 48_000)
