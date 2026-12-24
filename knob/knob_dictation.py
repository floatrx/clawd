"""The knob's dictation → text, shared by the relay (BLE / USB) and the bridge (remote mode, POST /api/voice).

  python3 knob/knob_dictation.py <adpcm file>  → {"text": "…"} or {"error": "…"} on stdout

The audio is the knob's IMA ADPCM (16 kHz mono, 4 bit). The text never goes to a log.
"""
import io
import json
import pathlib
import sys
import urllib.error
import urllib.request
import uuid
import wave

OPENAI_KEY_FILE = pathlib.Path.home() / ".config/orca-deck/openai.key"
TRANSCRIBE_MODEL = "gpt-4o-transcribe"
# Without a hint gpt-4o-transcribe heard Ukrainian as Czech ("Okej, testujeme"). The hint must not read like a
# sentence: a list of terms or a sample phrase came back as the transcript itself (measured 2026-11-14).
TRANSCRIBE_PROMPT = "Українська мова."

STEPS = [7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107,
         118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963,
         1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894,
         6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794,
         32767]
INDEX_SHIFT = [-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8]


def adpcm_to_wav(data):
    """The knob's IMA ADPCM (two 4-bit codes per byte, low nibble first, one stream from predictor 0) → WAV bytes."""
    predictor, index, pcm = 0, 0, bytearray()
    for byte in data:
        for code in (byte & 0x0F, byte >> 4):
            step = STEPS[index]
            delta = step >> 3
            if code & 4: delta += step
            if code & 2: delta += step >> 1
            if code & 1: delta += step >> 2
            predictor = max(-32768, min(32767, predictor - delta if code & 8 else predictor + delta))
            index = max(0, min(88, index + INDEX_SHIFT[code]))
            pcm += predictor.to_bytes(2, "little", signed=True)
    # Peak-normalise: the knob's fixed +18 dB still left quiet speech that gpt-4o-transcribe answered with its own
    # prompt (a known failure on faint audio, seen 2026-11-14).
    samples = memoryview(bytes(pcm)).cast("h")
    peak = max((abs(v) for v in samples), default=0)
    if peak:
        gain = min(16.0, 0.9 * 32767 / peak)
        pcm = bytearray(b"".join(max(-32768, min(32767, int(v * gain))).to_bytes(2, "little", signed=True) for v in samples))
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(bytes(pcm))
    return out.getvalue()


def transcribe(wav):
    """OpenAI speech to text. Returns (text, error)."""
    try:
        key = OPENAI_KEY_FILE.read_text().strip()
    except OSError:
        return "", "no OpenAI key on the Mac"
    boundary = uuid.uuid4().hex
    fields = {"model": TRANSCRIBE_MODEL, "prompt": TRANSCRIBE_PROMPT}
    body = b"".join(f"--{boundary}\r\nContent-Disposition: form-data; name=\"{k}\"\r\n\r\n{v}\r\n".encode()
                    for k, v in fields.items())
    body += (f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"knob.wav\"\r\n"
             "Content-Type: audio/wav\r\n\r\n").encode() + wav + f"\r\n--{boundary}--\r\n".encode()
    request = urllib.request.Request("https://api.openai.com/v1/audio/transcriptions", data=body, method="POST",
                                     headers={"Authorization": "Bearer " + key,
                                              "Content-Type": f"multipart/form-data; boundary={boundary}"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            text = json.loads(response.read()).get("text", "")
        # On silence the model answers with its own prompt ("Українська мова." after 4 s of a quiet room).
        if text.strip(" .!?").lower() == TRANSCRIBE_PROMPT.strip(" .!?").lower():
            return "", "heard nothing"
        return text, ""
    except urllib.error.HTTPError as error:
        return "", f"OpenAI HTTP {error.code}"
    except Exception as error:
        return "", str(error)[:80]


if __name__ == "__main__":
    try:
        audio = pathlib.Path(sys.argv[1]).read_bytes()
    except (IndexError, OSError) as error:
        print(json.dumps({"error": f"no audio: {type(error).__name__}"}))
        sys.exit(0)
    text, error = transcribe(adpcm_to_wav(audio))
    print(json.dumps({"error": error} if error else {"text": text}, ensure_ascii=False))
