"""Keep a small PCM pre-roll in RAM and write one marked utterance to WAV."""
import os
import selectors
import signal
import subprocess
import sys
import time
import wave


def capture(command, marker, destination):
    parent = os.getppid()
    recorder = subprocess.Popen(command, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL)
    history = bytearray()
    recording = None
    stop_at = None
    ready = False
    last_audio = time.monotonic()
    try:
        with selectors.DefaultSelector() as events:
            events.register(recorder.stdout, selectors.EVENT_READ)
            while os.getppid() == parent:
                if recording and stop_at is None and os.path.getsize(marker) > 0:
                    stop_at = time.monotonic() + 0.12  # drain the last device buffers
                if stop_at is not None and time.monotonic() >= stop_at:
                    return
                if not events.select(0.05):
                    if time.monotonic() - last_audio > 8:
                        raise RuntimeError("microphone stopped delivering audio")
                    continue
                samples = os.read(recorder.stdout.fileno(), 8192)
                if not samples:
                    raise RuntimeError("microphone stream ended")
                last_audio = time.monotonic()
                if not recording and os.path.exists(marker):
                    recording = wave.open(destination, "wb")
                    recording.setparams((1, 2, 16000, 0, "NONE", ""))
                    recording.writeframesraw(history)
                if recording:
                    recording.writeframesraw(samples)
                else:
                    history.extend(samples)
                    del history[:-8000]  # 250 ms at 16 kHz, mono signed 16-bit
                if not ready:
                    print("ready", flush=True)
                    ready = True
    finally:
        if recording:
            recording.close()
        recorder.stdout.close()
        recorder.terminate()
        try:
            recorder.wait(timeout=1)
        except subprocess.TimeoutExpired:
            recorder.kill()
            recorder.wait()


if __name__ == "__main__":
    def terminate(signum, frame):
        raise SystemExit(1)

    signal.signal(signal.SIGTERM, terminate)
    microphone, mic, marker, destination = sys.argv[1:]
    capture([microphone, mic], marker, destination)
