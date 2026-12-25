import sys
import wave

source, folder = sys.argv[1:]
with wave.open(source, "rb") as reader:
    parameters, frames = reader.getparams(), reader.readframes(reader.getnframes())
silence = bytes(parameters.framerate * parameters.sampwidth * parameters.nchannels * 5)
for name, data in {"short": frames, "long": frames * 5, "longer": frames * 12, "silent": silence}.items():
    with wave.open(f"{folder}/{name}.wav", "wb") as writer:
        writer.setparams(parameters)
        writer.writeframes(data)
