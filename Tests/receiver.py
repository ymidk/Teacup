"""Local fixture for SoundShelf's Swift integration checks."""
import json
import random
import struct
import subprocess
import sys
import threading
import time
import wave
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from xml.sax.saxutils import escape

SERVICE = "urn:schemas-upnp-org:service:AVTransport:1"
DEVICE_ID = "A001AD00-ABCD-4000-8000-D00100000001"
CANCELLATION_CASES = {"replace", "pause", "switch-output"}


class Renderer:
    def __init__(self):
        self.lock = threading.Lock()
        self.loads = self.plays = self.stops = 0
        self.uri = "http://127.0.0.1/previous-track"
        self.started = None
        self.next_uri = None
        self.provisional_play = False
        self.report_false_start = False
        self.paused = False
        self.played_old = False

    def command(self, mode, action, fields):
        with self.lock:
            if action == "SetAVTransportURI":
                self.loads += 1
                if mode == "missing-uri" and self.loads == 1:
                    return 3.1, {}
                self.uri = fields["CurrentURI"]
                self.started = None
                self.provisional_play = False
                self.paused = False
            elif action == "SetNextAVTransportURI":
                self.next_uri = fields["NextURI"]
            elif action == "Play":
                self.plays += 1
                if mode == "missing-play" and self.plays == 1:
                    return 3.1, {}
                if mode in CANCELLATION_CASES and self.plays == 1:
                    return 2.0, {}
                self.played_old |= self.uri.endswith("/previous-track")
                if mode == "false-start-paused":
                    self.report_false_start = True
                    return 0, {}
                self.started = time.monotonic()
                if mode == "lost-reply" and self.plays == 1:
                    return 3.1, {}
            elif action == "Stop":
                self.stops += 1
                self.started = None
            elif action == "GetTransportInfo":
                if self.report_false_start:
                    self.report_false_start = False
                    self.paused = True
                    return 0, {"CurrentTransportState": "PLAYING"}
                if self.paused:
                    return 0, {"CurrentTransportState": "PAUSED_PLAYBACK"}
                return 0, {"CurrentTransportState": "PLAYING" if self.started is not None or self.provisional_play else "STOPPED"}
            elif action == "GetPositionInfo":
                elapsed = int(time.monotonic() - self.started) if self.started is not None else 0
                return 0, {"TrackURI": self.uri, "RelTime": f"00:00:{elapsed:02d}", "TrackDuration": "00:00:30"}
            return 0, {}

    def advance(self, *, playing):
        with self.lock:
            self.uri = self.next_uri
            self.next_uri = None
            self.started = time.monotonic() if playing else None
            self.provisional_play = not playing

    def stall(self):
        with self.lock:
            self.provisional_play = False

    def counts(self):
        with self.lock:
            return {"loads": self.loads, "plays": self.plays, "stops": self.stops, "playedOld": self.played_old}


class Fixture(BaseHTTPRequestHandler):
    renderers = {key: Renderer() for key in ("missing-uri", "missing-play", "lost-reply", "handoff", "stopped-handoff", "false-start-paused", *CANCELLATION_CASES)}

    def log_message(self, *_):
        pass

    def reply(self, body, kind="text/xml"):
        encoded = body if isinstance(body, bytes) else body.encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(encoded)))
            self.end_headers()
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        parts = self.path.strip("/").split("/")
        if self.path == "/buffered-flac":
            self.reply(Path(".build/tests/backpressure-audio.flac").read_bytes(), "audio/flac")
            return
        if self.path == "/waveform":
            self.reply(Path(".build/tests/waveform.flac").read_bytes(), "audio/flac")
            return
        if self.path.startswith("/rest/"):
            response = {"status": "ok", "version": "1.16.1", "type": "fixture"}
            endpoint = self.path.split("?", 1)[0]
            repeat = {"id": "heard-sibling", "title": "Another Song", "albumId": "heard-album"}
            if endpoint == "/rest/getSonicSimilarTracks.view":
                response["sonicMatch"] = [{"entry": repeat}]
            elif endpoint == "/rest/getRandomSongs.view":
                fresh = {"id": "unplayed-library-song", "title": "Unplayed Song", "albumId": "unplayed-album"}
                response["randomSongs"] = {"song": [repeat, fresh]}
            self.reply(json.dumps({"subsonic-response": response}), "application/json")
            return
        if len(parts) != 2 or parts[0] not in self.renderers:
            self.send_error(404)
            return
        mode, endpoint = parts
        if endpoint == "counts":
            self.reply(json.dumps(self.renderers[mode].counts()), "application/json")
        elif endpoint == "advance" and mode in {"handoff", "stopped-handoff"}:
            self.renderers[mode].advance(playing=mode == "handoff")
            self.reply("{}", "application/json")
        elif endpoint == "stall" and mode == "stopped-handoff":
            self.renderers[mode].stall()
            self.reply("{}", "application/json")
        elif endpoint == "description":
            self.reply(
                f"<root><device><friendlyName>Test Receiver</friendlyName><UDN>uuid:{DEVICE_ID}</UDN>"
                f"<serviceList><service><serviceType>{SERVICE}</serviceType><controlURL>/{mode}/control</controlURL>"
                "</service></serviceList></device></root>"
            )
        else:
            self.send_error(404)

    def do_POST(self):
        mode = self.path.strip("/").split("/")[0]
        if mode not in self.renderers:
            self.send_error(404)
            return
        action = self.headers["SOAPAction"].strip('"').split("#")[-1]
        doc = ET.fromstring(self.rfile.read(int(self.headers["Content-Length"])))
        fields = {element.tag.rsplit("}", 1)[-1]: element.text for element in doc.iter()}
        delay, response = self.renderers[mode].command(mode, action, fields)
        time.sleep(delay)
        body = "".join(f"<{key}>{escape(value)}</{key}>" for key, value in response.items())
        self.reply(
            '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
            f'<u:{action}Response xmlns:u="{SERVICE}">{body}</u:{action}Response></s:Body></s:Envelope>'
        )


def prepare_waveform_audio():
    path = Path(".build/tests/waveform.wav")
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as audio:
        audio.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
        quiet = bytes(16_000)
        pulse = struct.pack("<hh", 16_000, -16_000) * 4_000
        audio.writeframes(quiet + pulse + quiet)
    subprocess.run(["/usr/bin/afconvert", "-f", "flac", "-d", "flac", str(path),
                    str(path.with_suffix(".flac"))], check=True)


if __name__ == "__main__":
    prepare_waveform_audio()
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        address = f"http://127.0.0.1:{server.server_port}"
        if sys.argv[1:] == ["--server-only"]:
            print(address, flush=True)
            server.serve_forever()
        else:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            audio = Path(".build/tests/fixture.flac").resolve()
            audio.write_bytes(bytes(range(256)) * 256)
            source = audio.with_name("backpressure-audio.wav")
            with wave.open(str(source), "wb") as wav:
                wav.setparams((2, 2, 44100, 0, "NONE", "not compressed"))
                wav.writeframes(random.Random(53).randbytes(44100 * 4 * 27))
            subprocess.run(["/usr/bin/afconvert", "-f", "flac", "-d", "flac", str(source),
                            str(source.with_suffix(".flac"))], check=True)
            sys.exit(subprocess.call([sys.argv[1], address, str(audio)]))
