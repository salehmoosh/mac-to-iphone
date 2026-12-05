#!/usr/bin/env python3
"""Local Mac to iPhone receiver: system audio PCM -> AAC HLS -> Safari."""
import http.server
import os
import errno
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import tempfile
from urllib.parse import unquote, urlsplit

HERE = Path(__file__).resolve().parent
PORT = int(os.getenv("RECEIVER_PORT", "8765"))
TOKEN = secrets.token_urlsafe(24)
ROOT = Path(tempfile.mkdtemp(prefix="audiosync-iphone-"))
CAPTURE = HERE / "capture-audio"
FFMPEG = shutil.which("ffmpeg")
if not FFMPEG:
    raise SystemExit("Missing ffmpeg. Install FFmpeg before starting the receiver.")
if os.getenv("RECEIVER_EXTERNAL_PCM") != "1" and not CAPTURE.exists():
    raise SystemExit("Standalone capture binary missing (not required for native Core Audio capture).")
HTML = """<!doctype html>
<html lang="en"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#0b1120"><title>Mac to iPhone</title>
<style>
*{box-sizing:border-box}body{margin:0;min-height:100dvh;background:#0b1120;color:#e9f4f2;
font:16px -apple-system,BlinkMacSystemFont,sans-serif;display:grid;place-items:center;padding:24px}
main{width:min(410px,100%);background:#172231;border:1px solid #30465a;border-radius:24px;
padding:30px;text-align:center;box-shadow:0 24px 70px #0007}h1{font-size:27px;margin:15px 0}
p{color:#aabdc9;line-height:1.5}.orb{font-size:55px}button{background:#51d6be;color:#06271e;
border:0;padding:17px 30px;border-radius:15px;font-size:18px;font-weight:700;width:100%}
audio{width:100%;margin-top:22px}small{color:#8ba8b5;display:block;margin-top:22px}
</style><main><div class="orb">♫</div><h1>Mac to iPhone</h1>
<p>Play your Mac's system audio on this iPhone. Keep this page open on your Wi-Fi.</p>
<button id="play">▶ Connect & Listen</button><p id="status">Ready to connect</p>
<audio id="audio" controls playsinline preload="none"></audio>
<small>Prototype • Local network only • Expect several seconds of delay • Phone lock/background playback may stop</small>
</main><script>
const audio=document.querySelector('#audio'), status=document.querySelector('#status');
document.querySelector('#play').onclick=async()=>{
  status.textContent="Connecting to Mac…";
  audio.src="stream.m3u8?t="+Date.now();
  try{await audio.play();status.textContent="Connected — listening to Mac";}
  catch(e){status.textContent="Tap play in the audio controls when the stream is ready."}
};
audio.onerror=()=>status.textContent="Stream not ready. Start audio on your Mac, then reconnect.";
audio.onplaying=()=>status.textContent="Connected — listening to Mac";
audio.onwaiting=()=>status.textContent="Buffering audio…";
</script></html>"""

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)
    def do_GET(self):
        url = urlsplit(self.path).path
        prefix = "/" + TOKEN + "/"
        if not url.startswith(prefix):
            self.send_error(404)
            return
        name = unquote(url[len(prefix):])
        if name in ("", "index.html"):
            data = HTML.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
            return
        if name not in ("stream.m3u8",) and not (
            name.startswith("part") and name.endswith(".ts")
            and name[4:-3].isdigit()
        ):
            self.send_error(404)
            return
        self.path = "/" + name
        return super().do_GET()
    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; media-src 'self'")
        super().end_headers()
    def log_message(self, fmt, *args):
        pass  # Do not log client addresses or secret pairing URLs.

def local_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 80))  # Documentation-only address; no packets sent
        return s.getsockname()[0]
    finally:
        s.close()

# Bind before spawning capture/encoder. A stale previous app may still own
# the preferred port. In that case, choose a free port and print its real URL.
try:
    server = http.server.ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
except OSError as error:
    if error.errno != errno.EADDRINUSE:
        raise
    server = http.server.ThreadingHTTPServer(("0.0.0.0", 0), Handler)
    print(f"Preferred port {PORT} was busy; selected another available port.", flush=True)
PORT = server.server_address[1]

externalPCM = os.getenv("RECEIVER_EXTERNAL_PCM") == "1"
capture = None if externalPCM else subprocess.Popen([str(CAPTURE)], stdout=subprocess.PIPE)
encoder = subprocess.Popen([
    FFMPEG, "-hide_banner", "-loglevel", "warning", "-nostdin",
    "-f", "f32le", "-ar", "48000", "-ac", "2", "-i", "pipe:0",
    "-c:a", "aac", "-b:a", "160k", "-f", "hls",
    "-hls_time", "1", "-hls_list_size", "5",
    "-hls_flags", "delete_segments+omit_endlist",
    "-hls_segment_filename", str(ROOT / "part%d.ts"),
    str(ROOT / "stream.m3u8")
], stdin=sys.stdin.buffer if externalPCM else capture.stdout)
if capture is not None:
    capture.stdout.close()
def request_shutdown(signum, frame):
    # Gracefully close the encoder, capture subprocess and temporary HLS files
    # when the Mac menu-bar app clicks Stop Streaming.
    raise KeyboardInterrupt

signal.signal(signal.SIGTERM, request_shutdown)
# When launched from the GUI, end the broadcast if its parent app crashes
# or is closed without using the explicit Stop control.
if externalPCM:
    original_parent = os.getppid()
    def watch_parent():
        while True:
            time.sleep(1.5)
            if os.getppid() != original_parent:
                os.kill(os.getpid(), signal.SIGTERM)
                return
    threading.Thread(target=watch_parent, name="parent-watch", daemon=True).start()
try:
    print("\nMac to iPhone receiver", flush=True)
    print(f"On your iPhone (same Wi-Fi), open: http://{local_ip()}:{PORT}/{TOKEN}/", flush=True)
    print("Press Control-C to stop. Audio capture requires macOS System Audio Recording permission.", flush=True)
    server.serve_forever()
except KeyboardInterrupt:
    pass
finally:
    server.server_close()
    encoder.terminate()
    if capture is not None:
        capture.terminate()
    try: encoder.wait(timeout=3)
    except subprocess.TimeoutExpired: encoder.kill()
    if capture is not None:
        try: capture.wait(timeout=3)
        except subprocess.TimeoutExpired: capture.kill()
    shutil.rmtree(ROOT, ignore_errors=True)
