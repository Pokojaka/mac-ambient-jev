import subprocess

import pytest

from common import voicevox_cli


class Result:
    def __init__(self, stdout=b""):
        self.stdout = stdout


def test_synthesis_posts_query_json_and_returns_it(monkeypatch, tmp_path):
    calls = []

    def fake_run(args, **kwargs):
        calls.append((args, kwargs))
        if args[-1].endswith("/audio_query"):
            return Result(b'{"accent_phrases":[],"speedScale":1.0}')
        kwargs["stdout"].write(b"RIFF")
        return Result()

    monkeypatch.setattr(subprocess, "run", fake_run)
    output = tmp_path / "out.wav"

    audio_query = voicevox_cli.synthesize(
        base_url="engine",
        text="テスト",
        style_id=3,
        output=output,
    )

    args, kwargs = calls[1]
    assert "--get" not in args
    assert args[-1].endswith("/synthesis?speaker=3")
    assert kwargs["input"] == b'{"accent_phrases":[],"speedScale":1.0}'
    assert audio_query == {"accent_phrases": [], "speedScale": 1.0}
    assert output.read_bytes() == b"RIFF"
    assert [path.name for path in tmp_path.iterdir()] == ["out.wav"]


def test_voice_styles_take_one_style_per_character(monkeypatch):
    speakers = (
        b'[{"name":"A","speaker_uuid":"uuid-a","styles":'
        b'[{"name":"normal","id":2},{"name":"sweet","id":0}]},'
        b'{"name":"B","speaker_uuid":"uuid-b","styles":'
        b'[{"name":"normal","id":3}]}]'
    )
    monkeypatch.setattr(
        subprocess,
        "run",
        lambda args, **kwargs: Result(speakers),
    )

    assert voicevox_cli.voice_styles("engine") == [
        voicevox_cli.VoiceStyle("uuid-a", "A", 2, "normal"),
        voicevox_cli.VoiceStyle("uuid-b", "B", 3, "normal"),
    ]


def test_failed_synthesis_keeps_existing_output(monkeypatch, tmp_path):
    output = tmp_path / "existing.wav"
    output.write_bytes(b"existing-good-audio")

    def fake_run(args, **kwargs):
        if args[-1].endswith("/audio_query"):
            return Result(b'{"accent_phrases":[]}')
        raise subprocess.CalledProcessError(22, args)

    monkeypatch.setattr(subprocess, "run", fake_run)

    with pytest.raises(subprocess.CalledProcessError):
        voicevox_cli.synthesize(
            base_url="engine",
            text="テスト",
            style_id=1,
            output=output,
        )

    assert output.read_bytes() == b"existing-good-audio"
    assert [path.name for path in tmp_path.iterdir()] == ["existing.wav"]


def _option(args, name):
    return args[args.index(name) + 1]


def test_every_curl_call_has_connect_and_total_timeouts(monkeypatch, tmp_path):
    calls = []

    def fake_run(args, **kwargs):
        calls.append(args)
        if args[-1].endswith("/version"):
            return Result(b'"0.1"')
        if args[-1].endswith("/speakers"):
            return Result(b"[]")
        if args[-1].endswith("/audio_query"):
            return Result(b"{}")
        kwargs["stdout"].write(b"RIFF")
        return Result()

    monkeypatch.setattr(subprocess, "run", fake_run)
    voicevox_cli.engine_version("engine")
    voicevox_cli.voice_styles("engine")
    voicevox_cli.synthesize(
        base_url="engine", text="a", style_id=1, output=tmp_path / "out.wav"
    )

    assert len(calls) == 4
    for args in calls:
        assert _option(args, "--connect-timeout") == str(
            voicevox_cli.CONNECT_TIMEOUT_SECONDS
        )
    assert _option(calls[0], "--max-time") == str(voicevox_cli.PROBE_MAX_TIME_SECONDS)
    assert _option(calls[1], "--max-time") == str(voicevox_cli.PROBE_MAX_TIME_SECONDS)
    assert _option(calls[2], "--max-time") == str(
        voicevox_cli.AUDIO_QUERY_MAX_TIME_SECONDS
    )
    assert _option(calls[3], "--max-time") == str(
        voicevox_cli.SYNTHESIS_MAX_TIME_SECONDS
    )


def test_curl_timeout_is_a_clear_error_without_retry(monkeypatch, tmp_path):
    calls = []

    def fake_run(args, **kwargs):
        calls.append(args)
        raise subprocess.CalledProcessError(
            voicevox_cli.CURL_OPERATION_TIMEOUT_EXIT_CODE, args
        )

    monkeypatch.setattr(subprocess, "run", fake_run)
    with pytest.raises(TimeoutError, match="timed out"):
        voicevox_cli.engine_version("engine")
    assert len(calls) == 1
    with pytest.raises(TimeoutError, match="/audio_query"):
        voicevox_cli.synthesize(
            base_url="engine", text="a", style_id=1, output=tmp_path / "out.wav"
        )
    assert list(tmp_path.iterdir()) == []
