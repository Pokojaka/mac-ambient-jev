"""One backend per process: load and encode times, peak memory, and the token IDs."""
import sys, time, json, resource, glob
from pathlib import Path
backend, src, models, wavs, out = sys.argv[1], *map(Path, sys.argv[2:6])
sys.path.insert(0, str(src))
import numpy as np, soundfile as sf
from ondevice.common.runtime import MelFrontend, MelConfig, Tokenizer
from ondevice.common.decoder import NativeDecoderSession, NativeDecoderWeights
onnx8, onnx16, cml = models/'onnx/Haas-ja-v1.5-int8', models/'onnx/Haas-ja-v1.5-fp16', models/'coreml/Haas-ja-v1.5-fp16'
cfg = json.loads((onnx8/'config.json').read_text())
fe = MelFrontend(onnx8, MelConfig(**cfg['mel'])); tok = Tokenizer(onnx8, cfg['punctuation']); W = NativeDecoderWeights(onnx8/'decoder.bin')
t = time.perf_counter()
if backend.startswith('coreml'):
    from ondevice.coreml.run import Transcriber
    d = models/'coreml'/('Haas-ja-v1.5-' + backend.split('-')[2])
    T = Transcriber(d, {'gpu': 'cpuAndGPU', 'cpu': 'cpuOnly', 'ane': 'cpuAndNeuralEngine'}[backend.split('-')[1]])
    enc = lambda m: T.encode(m)
else:
    import onnxruntime as ort
    o = ort.SessionOptions(); o.intra_op_num_threads = 3 if (__import__('os').cpu_count() < 4) else 4
    if backend == 'webgpu':
        import onnxruntime_ep_webgpu as G
        ort.register_execution_provider_library('webgpu_ep', G.get_library_path())
        devs = [x for x in ort.get_ep_devices() if x.ep_name == G.get_ep_name()]
        print('devices', [(x.ep_name, str(x.device.type), x.device.vendor, dict(x.device.metadata)) for x in devs], flush=True)
        o.add_provider_for_devices(devs[:1], {})
    s = ort.InferenceSession(str((onnx16 if backend == 'webgpu' else onnx8)/'encoder.onnx'), o)
    def enc(m):
        p, l = s.run(None, dict(mel=np.ascontiguousarray(m[None], np.float32), speaker_embedding=np.zeros((1, 192), np.float32), speaker_weight=np.zeros(1, np.float32)))
        return p[0, :l[0]]
res = dict(backend=backend, load=time.perf_counter() - t, clips=[])
files = sorted(wavs.glob('*.wav'))
for r in range(3):
    for f in files:
        a, sr = sf.read(f, dtype='float32'); assert sr == 16000
        m = fe(a); t = time.perf_counter(); p = enc(m); dt = time.perf_counter() - t
        ids = []; NativeDecoderSession(W, cfg['durations'], cfg['max_symbols'], mode=0).decode_chunk(p, ids)
        res['clips'].append(dict(name=f.name, round=r, seconds=len(a)/sr, encode=dt, ids=ids, text=tok.text(ids)))
res['peak_mb'] = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1e6
out.mkdir(exist_ok=True); (out/f'{backend}.json').write_text(json.dumps(res, ensure_ascii=False))
c = res['clips']; one = lambda r: sum(x['seconds'] for x in c if x['round'] == r)/sum(x['encode'] for x in c if x['round'] == r)
base = out/'cpu.json'; same = ''
if base.exists():
    b = json.loads(base.read_text())['clips']; same = f"same tokens as cpu int8: {sum(x['ids'] == y['ids'] for x, y in zip(c, b))}/{len(c)}"
print('RESULT', backend, f"load {res['load']:.1f}s first-clip {c[0]['encode']:.2f}s", 'encoder RTFx per round', [round(one(r), 1) for r in range(3)], f"long clip {min(x['encode'] for x in c if x['name'] == 'voicevox_long.wav')*1000:.0f}ms", f"peak {res['peak_mb']:.0f}MB", same, flush=True)
