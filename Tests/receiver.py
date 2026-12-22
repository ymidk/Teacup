"""Local fixture for Teacup's Swift integration checks."""
import json
import random
import socket
import struct
import subprocess
import sys
import threading
import time
import wave
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit
from xml.sax.saxutils import escape

SERVICE = "urn:schemas-upnp-org:service:AVTransport:1"
DEVICE_ID = "A001AD00-ABCD-4000-8000-D00100000001"
CANCELLATION_CASES = {"replace", "pause", "switch-output"}
SILENT_STALL_CASES = {"silent-stall-playing", "silent-stall-timeout", "silent-stall-stopped", "silent-stall-stopped-other-uri"}


class Renderer:
    def __init__(self):
        self.lock = threading.Lock()
        self.gate = threading.Event()
        self.loads = self.plays = self.stops = self.next_loads = self.pauses = self.polls = self.seeks = 0
        self.uri = "http://127.0.0.1/previous-track"
        self.started = None
        self.virtual_offset = 0.0
        self.pre_seek_offset = None
        self.next_uri = None
        self.provisional_play = False
        self.report_false_start = False
        self.paused = False
        self.played_old = False
        self.frozen_position = None
        self.stalled_state = None
        self.stalled_uri = None
        self.stream_sock = None

    def close_stream_socket(self):
        sock = self.stream_sock
        self.stream_sock = None
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass

    def open_stalled_stream(self, uri):
        parsed = urlsplit(uri)
        if not parsed.hostname or not parsed.port:
            return
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16_384)
            sock.settimeout(2.0)
            sock.connect((parsed.hostname, parsed.port))
            req = f"GET {parsed.path} HTTP/1.1\r\nHost: {parsed.hostname}\r\n\r\n".encode()
            sock.sendall(req)
            sock.recv(16_384)
        except OSError:
            sock.close()
            return
        with self.lock:
            if self.uri != uri:
                sock.close()
                return
            self.close_stream_socket()
            self.stream_sock = sock

    def drop_stream(self, uri):
        # A woken Denon fetches the start of the audio, then drops the connection and sits in STOPPED.
        self.open_stalled_stream(uri)
        with self.lock:
            self.close_stream_socket()

    def freeze(self, *, state="PLAYING", clear_uri=False):
        with self.lock:
            pos = int(self.elapsed_seconds()) if self.started is not None else 0
            self.frozen_position = pos
            self.stalled_state = state
            self.stalled_uri = "" if clear_uri else None
            return {"position": pos}

    def elapsed_seconds(self):
        if self.started is None:
            return 0.0
        return max(0.0, (time.monotonic() - self.started) + self.virtual_offset)

    def tick(self, seconds):
        with self.lock:
            if self.started is not None:
                self.virtual_offset += seconds

    def release_gate(self):
        self.gate.set()

    def wait_gate(self, timeout):
        self.gate.wait(timeout)

    def command(self, mode, action, fields):
        with self.lock:
            if action == "SetAVTransportURI":
                self.loads += 1
                if mode == "missing-uri" and self.loads == 1:
                    return ("sleep", 0.4), {}
                if mode == "denon-wake" and self.loads == 1:
                    return ("none", 0), {"errorCode": "701"}
                self.uri = fields["CurrentURI"]
                self.started = None
                self.virtual_offset = 0.0
                self.pre_seek_offset = None
                self.provisional_play = False
                self.paused = False
                self.frozen_position = None
                self.stalled_state = None
                self.stalled_uri = None
                self.close_stream_socket()
            elif action == "SetNextAVTransportURI":
                self.next_uri = fields["NextURI"]
                if mode in {"slow-queue-update", "slow-catalog-update", "rapid-skip-preload"} and self.next_loads == 0:
                    self.gate.clear()
                    self.next_loads += 1
                    return ("gate", 2.0), {}
                self.next_loads += 1
            elif action == "Play":
                if (mode in CANCELLATION_CASES and self.plays == 0) or (mode == "rapid-skip" and self.plays == 1):
                    self.gate.clear()
                    self.plays += 1
                    return ("gate", 2.0), {}
                self.plays += 1
                if mode == "missing-play" and self.plays == 1:
                    return ("sleep", 0.4), {}
                self.played_old |= self.uri.endswith("/previous-track")
                if mode == "denon-wake-drop" and self.loads == 1:
                    return ("stream-drop", self.uri), {}
                if mode == "denon-wake-stuck-drop" and self.loads == 1:
                    self.stalled_state = "TRANSITIONING"
                    return ("stream-drop", self.uri), {}
                if mode == "false-start-paused":
                    self.report_false_start = True
                    return ("none", 0), {}
                self.paused = False
                self.started = time.monotonic()
                if self.pre_seek_offset is not None:
                    self.virtual_offset = self.pre_seek_offset
                    self.pre_seek_offset = None
                else:
                    self.virtual_offset = 0.0
                if mode == "lost-reply" and self.plays == 1:
                    return ("sleep", 0.4), {}
                if mode in SILENT_STALL_CASES and self.loads == 1:
                    return ("stream-stall", self.uri), {}
            elif action == "Seek":
                self.seeks += 1
                if mode == "reject-pre-seek" and self.started is None:
                    return ("none", 0), {"errorCode": "701"}
                target = fields.get("Target", "")
                parts = target.split(":")
                if len(parts) == 3:
                    try:
                        seconds = int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
                        if self.started is None:
                            self.pre_seek_offset = seconds
                        else:
                            self.started = time.monotonic()
                            self.virtual_offset = seconds
                    except ValueError:
                        pass
            elif action == "Pause":
                self.paused = True
                if mode == "slow-queue-update":
                    self.gate.clear()
                    self.pauses += 1
                    return ("gate", 1.0), {}
                self.pauses += 1
            elif action == "Stop":
                self.stops += 1
                self.started = None
                self.virtual_offset = 0.0
                self.pre_seek_offset = None
                self.frozen_position = None
                self.stalled_state = None
                self.stalled_uri = None
                self.close_stream_socket()
            elif action == "GetTransportInfo":
                self.polls += 1
                if self.stalled_state is not None:
                    return ("none", 0), {"CurrentTransportState": self.stalled_state}
                if self.report_false_start:
                    self.report_false_start = False
                    self.paused = True
                    return ("none", 0), {"CurrentTransportState": "PLAYING"}
                if mode in {"end-clock-reset", "end-clock-reset-silence"} and self.loads == 1 and self.started is not None:
                    if self.elapsed_seconds() >= 6:
                        return ("none", 0), {"CurrentTransportState": "STOPPED"}
                if self.paused:
                    return ("none", 0), {"CurrentTransportState": "PAUSED_PLAYBACK"}
                if mode == "slow-transition" and self.started is not None and self.elapsed_seconds() < 5:
                    return ("none", 0), {"CurrentTransportState": "TRANSITIONING"}
                return ("none", 0), {"CurrentTransportState": "PLAYING" if self.started is not None or self.provisional_play else "STOPPED"}
            elif action == "GetPositionInfo":
                if self.frozen_position is not None:
                    elapsed = self.frozen_position
                    uri = self.stalled_uri if self.stalled_uri is not None else self.uri
                    return ("none", 0), {"TrackURI": uri, "RelTime": f"{elapsed // 3600:02d}:{(elapsed % 3600) // 60:02d}:{elapsed % 60:02d}", "TrackDuration": "00:00:30"}
                elapsed = int(self.elapsed_seconds()) if self.started is not None else 0
                if mode == "slow-position":
                    elapsed = max(0, elapsed - 4)
                if mode == "slow-transition":
                    elapsed = max(0, elapsed - 5)
                if mode in {"end-clock-reset", "end-clock-reset-silence"} and self.loads == 1:
                    if 2 <= elapsed < 4:
                        elapsed = 28
                    elif elapsed >= 4:
                        elapsed = 0
                duration = "00:03:00" if mode == "delayed-arm" else "00:00:30"
                return ("none", 0), {"TrackURI": self.uri, "RelTime": f"{elapsed // 3600:02d}:{(elapsed % 3600) // 60:02d}:{elapsed % 60:02d}", "TrackDuration": duration}
            return ("none", 0), {}

    def advance(self, *, playing):
        with self.lock:
            self.uri = self.next_uri
            self.next_uri = None
            self.started = time.monotonic() if playing else None
            self.virtual_offset = 0.0
            self.provisional_play = not playing

    def stall(self):
        with self.lock:
            self.provisional_play = False

    def counts(self):
        with self.lock:
            return {"loads": self.loads, "plays": self.plays, "stops": self.stops, "playedOld": self.played_old, "nextLoads": self.next_loads, "pauses": self.pauses, "polls": self.polls, "seeks": self.seeks}


class DenonTelnetStub:
    def __init__(self):
        self.lock = threading.Lock()
        self.power = "ZMOFF"
        self.source = "SITV"
        self.connections = 0
        self.ignored_initial_sinet = False
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            with self.lock:
                self.connections += 1
            threading.Thread(target=self.handle, args=(conn,), daemon=True).start()

    def handle(self, conn):
        with conn:
            buf = b""
            while True:
                data = conn.recv(256)
                if not data:
                    return
                buf += data
                while b"\r" in buf:
                    raw, buf = buf.split(b"\r", 1)
                    cmd = raw.decode("utf-8", errors="ignore").strip()
                    reply = self.process(cmd)
                    if reply:
                        conn.sendall((reply + "\r").encode())

    def process(self, cmd):
        with self.lock:
            if cmd == "ZM?":
                return self.power
            if cmd == "ZMON":
                self.power = "ZMON"
                return "ZMON"
            if cmd == "SI?":
                return self.source
            if cmd == "SINET":
                if not self.ignored_initial_sinet:
                    # Simulate a Denon ignoring SINET immediately after ZMON while powering on.
                    self.ignored_initial_sinet = True
                    return None
                self.source = "SINET"
                return "SINET"
            return None

    def state(self):
        with self.lock:
            return {"port": self.port, "power": self.power, "source": self.source, "connections": self.connections}


class Fixture(BaseHTTPRequestHandler):
    denon_telnet = DenonTelnetStub()
    renderers = {key: Renderer() for key in ("missing-uri", "missing-play", "lost-reply", "handoff", "stopped-handoff", "false-start-paused", "slow-position", "slow-transition", "sleep-pause", "sleep-stay-paused", "cruise", "slow-queue-update", "slow-catalog-update", "rapid-skip", "rapid-skip-preload", "end-clock-reset", "end-clock-reset-silence", "denon-wake", "denon-wake-drop", "denon-wake-stuck-drop", "switch-loop", "delayed-arm", "flac-slice-resume", "pre-seek", "reject-pre-seek", "command-menu-cast-pause", *CANCELLATION_CASES, *SILENT_STALL_CASES)}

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

    waveform_requests = 0
    genre_requests = 0
    scrobbles = []
    release_scan_503_artist_calls = 0
    release_scan_503_album_calls = 0

    def do_HEAD(self):
        parsed = urlsplit(self.path)
        endpoint = parsed.path
        qs = parse_qs(parsed.query)
        if endpoint == "/rest/stream.view" and qs.get("id", [""])[0] == "broken-fixture":
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.send_header("Connection", "close")
            self.end_headers()
            return
        self.send_error(404)

    def do_GET(self):
        parsed = urlsplit(self.path)
        parts = parsed.path.strip("/").split("/")
        if self.path == "/denon-telnet":
            self.reply(json.dumps(type(self).denon_telnet.state()), "application/json")
            return
        if self.path == "/scrobbles":
            self.reply(json.dumps(type(self).scrobbles), "application/json")
            return
        if self.path == "/genre-request-count":
            self.reply(json.dumps(type(self).genre_requests), "application/json")
            return
        if self.path == "/waveform-request-count":
            self.reply(json.dumps(type(self).waveform_requests), "application/json")
            return
        if self.path == "/waveform-prefix":
            type(self).waveform_requests += 1
            audio = Path(".build/tests/backpressure-audio.flac")
            limit = {"bytes=0-1048575": 1024 * 1024, "bytes=0-524287": 512 * 1024}.get(self.headers.get("Range"))
            if limit is not None:
                with audio.open("rb") as stream:
                    prefix = stream.read(limit)
                self.send_response(206)
                self.send_header("Content-Type", "audio/flac")
                self.send_header("Content-Range", f"bytes 0-{len(prefix) - 1}/{audio.stat().st_size}")
                self.send_header("Content-Length", str(len(prefix)))
                self.end_headers()
                self.wfile.write(prefix)
            else:
                self.reply(audio.read_bytes(), "audio/flac")
            return
        if self.path == "/buffered-flac":
            self.reply(Path(".build/tests/backpressure-audio.flac").read_bytes(), "audio/flac")
            return
        if self.path == "/waveform":
            self.reply(Path(".build/tests/waveform.flac").read_bytes(), "audio/flac")
            return
        if self.path.startswith("/rest/"):
            response = {"status": "ok", "version": "1.16.1", "type": "fixture"}
            endpoint = self.path.split("?", 1)[0]
            qs = parse_qs(parsed.query)
            if endpoint == "/rest/stream.view":
                song_id = qs.get("id", [""])[0]
                if song_id == "broken-fixture":
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.send_header("Connection", "close")
                    self.end_headers()
                elif song_id == "subsonic-missing":
                    self.reply(json.dumps({"subsonic-response": {
                        "status": "failed", "version": "1.16.1", "error": {"code": 70, "message": "MediaFile not found"}
                    }}), "application/json; charset=utf-8")
                elif song_id == "subsonic-auth":
                    self.reply(json.dumps({"subsonic-response": {
                        "status": "failed", "version": "1.16.1", "error": {"code": 40, "message": "Wrong username or password"}
                    }}), "application/json")
                elif song_id == "subsonic-forbidden":
                    self.reply(json.dumps({"subsonic-response": {
                        "status": "failed", "version": "1.16.1", "error": {"code": 50, "message": "Not authorized"}
                    }}), "application/json")
                elif song_id == "subsonic-generic":
                    self.reply(json.dumps({"subsonic-response": {
                        "status": "failed", "version": "1.16.1", "error": {"code": 0, "message": "I/O error"}
                    }}), "application/json")
                elif song_id == "http-500-audio":
                    body = b"error"
                    self.send_response(500)
                    self.send_header("Content-Type", "audio/flac")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif song_id == "html-200":
                    self.reply("<html><body>Sign in</body></html>", "text/html; charset=utf-8")
                else:
                    data = Path(".build/tests/fixture.flac").read_bytes()
                    rng = self.headers.get("Range")
                    if rng and rng.startswith("bytes="):
                        start_s, end_s = rng[6:].split("-", 1)
                        start = int(start_s) if start_s else 0
                        end = min(int(end_s) if end_s else len(data) - 1, len(data) - 1)
                        chunk = data[start : end + 1]
                        self.send_response(206)
                        self.send_header("Content-Type", "audio/flac")
                        self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
                        self.send_header("Content-Length", str(len(chunk)))
                        self.end_headers()
                        self.wfile.write(chunk)
                    else:
                        self.reply(data, "audio/flac")
                return
            if endpoint == "/rest/scrobble.view":
                type(self).scrobbles.append(self.path.split("?", 1)[1])
            repeat = {"id": "heard-sibling", "title": "Another Song", "albumId": "heard-album"}
            if endpoint == "/rest/getArtists.view":
                user = qs.get("u", [""])[0]
                if user == "command-menu-a":
                    response["artists"] = {"index": [{"artist": [
                        {"id": "a-artist-1", "name": "Shared Artist"},
                    ]}]}
                elif user == "command-menu-b":
                    response["artists"] = {"index": [{"artist": [
                        {"id": "b-artist-1", "name": "Shared Artist"},
                    ]}]}
                elif user == "release-scan-503":
                    type(self).release_scan_503_artist_calls += 1
                    artists = [{"id": "ar-national", "name": "The National"}]
                    if type(self).release_scan_503_artist_calls >= 3:
                        artists.append({"id": "ar-second", "name": "Second Artist"})
                    response["artists"] = {"index": [{"artist": artists}]}
                else:
                    artists = [
                        {"id": str(number), "name": f"Artist {number:02}"} for number in range(1, 43)
                    ]
                    if qs.get("u", [""])[0] != "release-scan":
                        artists.extend([
                            {"id": "ar-deadmau5", "name": "Deadmau5", "coverArt": "ca-deadmau5", "albumCount": 2},
                            {"id": "ar-deadmau5-lights", "name": "deadmau5 & Lights", "coverArt": "ca-dm-lights", "albumCount": 1},
                            {"id": "ar-flume", "name": "Flume", "coverArt": "ca-flume", "albumCount": 2},
                            {"id": "ar-emma-flume", "name": "Emma Louise & Flume", "coverArt": "ca-emma-flume", "albumCount": 1},
                            {"id": "ar-simon-garfunkel", "name": "Simon & Garfunkel", "coverArt": "ca-sg", "albumCount": 2},
                        ])
                    response["artists"] = {"index": [{"artist": artists}]}
            elif endpoint == "/rest/getArtist.view":
                artist_id = qs.get("id", [""])[0]
                catalog = {
                    "ar-deadmau5": {
                        "id": "ar-deadmau5",
                        "name": "Deadmau5",
                        "coverArt": "ca-deadmau5",
                        "albumCount": 2,
                        "album": [
                            {"id": "al-dm-1", "name": "4x4=12", "artist": "Deadmau5", "artistId": "ar-deadmau5", "year": 2010},
                            {"id": "al-dm-2", "name": "Random Album Title", "artist": "Deadmau5", "artistId": "ar-deadmau5", "year": 2008},
                        ],
                    },
                    "ar-deadmau5-lights": {
                        "id": "ar-deadmau5-lights",
                        "name": "deadmau5 & Lights",
                        "coverArt": "ca-dm-lights",
                        "albumCount": 1,
                        "album": [
                            {
                                "id": "al-dm-lights",
                                "name": "When the Summer Dies",
                                "artist": "deadmau5 & Lights",
                                "artistId": "ar-deadmau5-lights",
                                "artists": [{"id": "ar-deadmau5-lights", "name": "deadmau5 & Lights"}],
                                "year": 2021,
                            }
                        ],
                    },
                    "ar-flume": {
                        "id": "ar-flume",
                        "name": "Flume",
                        "coverArt": "ca-flume",
                        "albumCount": 2,
                        "album": [
                            {"id": "al-flume-1", "name": "Skin", "artist": "Flume", "artistId": "ar-flume", "year": 2016},
                            {"id": "al-flume-2", "name": "Hi This Is Flume", "artist": "Flume", "artistId": "ar-flume", "year": 2019},
                        ],
                    },
                    "ar-emma-flume": {
                        "id": "ar-emma-flume",
                        "name": "Emma Louise & Flume",
                        "coverArt": "ca-emma-flume",
                        "albumCount": 1,
                        "album": [
                            {
                                "id": "al-emma-flume",
                                "name": "DUMB",
                                "artist": "Emma Louise & Flume",
                                "artistId": "ar-emma-flume",
                                "artists": [{"id": "ar-emma-flume", "name": "Emma Louise & Flume"}],
                                "year": 2025,
                            }
                        ],
                    },
                    "ar-simon-garfunkel": {
                        "id": "ar-simon-garfunkel",
                        "name": "Simon & Garfunkel",
                        "coverArt": "ca-sg",
                        "albumCount": 2,
                        "album": [
                            {"id": "al-sg-1", "name": "Bridge Over Troubled Water", "artist": "Simon & Garfunkel", "artistId": "ar-simon-garfunkel", "year": 1970},
                            {"id": "al-sg-2", "name": "Bookends", "artist": "Simon & Garfunkel", "artistId": "ar-simon-garfunkel", "year": 1968},
                        ],
                    },
                    "ar-dup-main": {
                        "id": "ar-dup-main",
                        "name": "DupMain",
                        "albumCount": 2,
                        "album": [
                            {"id": "al-dup-shared", "name": "Shared Album", "artist": "DupMain & DupGuest", "artistId": "ar-dup-collab", "year": 2022},
                            {"id": "al-dup-solo", "name": "Solo Album", "artist": "DupMain", "artistId": "ar-dup-main", "year": 2020},
                        ],
                    },
                    "ar-dup-collab": {
                        "id": "ar-dup-collab",
                        "name": "DupMain & DupGuest",
                        "albumCount": 2,
                        "album": [
                            {"id": "al-dup-shared", "name": "Shared Album", "artist": "DupMain & DupGuest", "artistId": "ar-dup-collab", "year": 2022},
                            {"id": "al-dup-extra", "name": "Extra Collab Album", "artist": "DupMain & DupGuest", "artistId": "ar-dup-collab", "year": 2023},
                        ],
                    },
                }
                if artist_id in catalog:
                    response["artist"] = catalog[artist_id]
                else:
                    response["status"] = "failed"
                    response["error"] = {"code": 70, "message": f"Artist not found: {artist_id}"}
            elif endpoint == "/rest/getAlbum.view":
                album_id = qs.get("id", [""])[0]
                albums = {
                    "al-dm-lights": {
                        "id": "al-dm-lights",
                        "name": "When the Summer Dies",
                        "artist": "deadmau5 & Lights",
                        "artistId": "ar-deadmau5-lights",
                        "artists": [{"id": "ar-deadmau5-lights", "name": "deadmau5 & Lights"}],
                        "year": 2021,
                        "song": [
                            {
                                "id": "tr-dm-lights-1",
                                "title": "When the Summer Dies",
                                "artist": "deadmau5 & Lights",
                                "artistId": "ar-deadmau5-lights",
                                "artists": [{"id": "ar-deadmau5-lights", "name": "deadmau5 & Lights"}],
                                "album": "When the Summer Dies",
                                "albumId": "al-dm-lights",
                                "duration": 215,
                            }
                        ],
                    },
                    "al-sg-1": {
                        "id": "al-sg-1",
                        "name": "Bridge Over Troubled Water",
                        "artist": "Simon & Garfunkel",
                        "artistId": "ar-simon-garfunkel",
                        "artists": [{"id": "ar-simon-garfunkel", "name": "Simon & Garfunkel"}],
                        "year": 1970,
                        "song": [
                            {
                                "id": "tr-sg-1",
                                "title": "Bridge Over Troubled Water",
                                "artist": "Simon & Garfunkel",
                                "artistId": "ar-simon-garfunkel",
                                "artists": [{"id": "ar-simon-garfunkel", "name": "Simon & Garfunkel"}],
                                "album": "Bridge Over Troubled Water",
                                "albumId": "al-sg-1",
                                "duration": 292,
                            }
                        ],
                    },
                }
                if album_id in albums:
                    response["album"] = albums[album_id]
                else:
                    response["status"] = "failed"
                    response["error"] = {"code": 70, "message": f"Album not found: {album_id}"}
            elif endpoint == "/rest/getSonicSimilarTracks.view":
                if "id=seed" in self.path:
                    response["sonicMatch"] = [{"entry": repeat}]
            elif endpoint == "/rest/getSimilarSongs.view":
                if "id=song-sim-seed" in self.path:
                    response["similarSongs"] = {"song": [
                        {"id": "song-similar-match", "title": "Track Match", "artist": "Close Artist", "albumId": "match-album", "duration": 210, "year": 2021, "genre": "Dream Pop"}
                    ]}
            elif endpoint == "/rest/getGenres.view":
                type(self).genre_requests += 1
                response["genres"] = {"genre": [{"value": "Dream Pop", "songCount": 12}, {"value": "Indie Rock", "songCount": 20}]}
            elif endpoint == "/rest/getRandomSongs.view":
                fresh = {"id": "unplayed-library-song", "title": "Unplayed Song", "albumId": "unplayed-album"}
                response["randomSongs"] = {"song": [repeat, fresh]}
            elif endpoint == "/rest/getTopSongs.view":
                artist_name = qs.get("artist", [""])[0].lower()
                if artist_name == "deadmau5":
                    response["topSongs"] = {"song": [
                        {"id": "top-dm-1", "title": "Strobe", "artist": "Deadmau5", "album": "For Lack of a Better Name", "albumId": "al-dm-1", "duration": 637},
                        {"id": "top-dm-1", "title": "Strobe (Duplicate)", "artist": "Deadmau5", "duration": 637},
                        {"id": "top-dm-vid", "title": "Strobe Video", "artist": "Deadmau5", "isVideo": True, "duration": 637},
                        {"id": "top-dm-2", "title": "Ghosts 'n' Stuff", "artist": "Deadmau5", "album": "For Lack of a Better Name", "albumId": "al-dm-1", "duration": 328},
                    ]}
                elif artist_name == "flume":
                    response["status"] = "failed"
                    response["error"] = {"code": 70, "message": "Top songs unavailable"}
            elif endpoint == "/rest/getAlbumList2.view":
                if qs.get("u", [""])[0] == "release-scan-503":
                    type(self).release_scan_503_album_calls += 1
                    if type(self).release_scan_503_album_calls >= 2:
                        self.send_response(503)
                        self.send_header("Content-Length", "0")
                        self.send_header("Connection", "close")
                        self.end_headers()
                        return
                    prev_year = int(qs.get("toYear", ["2025"])[0])
                    response["albumList2"] = {"album": [
                        {"id": "al-prev-year", "name": "Late Year LP", "artist": "The National",
                         "artistId": "ar-national", "year": prev_year, "releaseTypes": ["album"]},
                    ]}
                elif qs.get("type", [""])[0] == "newest":
                    response["albumList2"] = {"album": [
                        {"id": "al-dm-lights", "name": "When the Summer Dies", "artist": "deadmau5 & Lights", "artistId": "ar-deadmau5-lights", "year": 2021},
                        {"id": "al-sg-1", "name": "Bridge Over Troubled Water", "artist": "Simon & Garfunkel", "artistId": "ar-simon-garfunkel", "year": 1970},
                    ]}
            elif endpoint == "/rest/getPlaylists.view":
                user = qs.get("u", [""])[0]
                if user == "command-menu-a":
                    response["playlists"] = {"playlist": [
                        {"id": "a-pl-1", "name": "Shared Playlist", "owner": "command-menu-a"},
                    ]}
                elif user == "command-menu-b":
                    response["playlists"] = {"playlist": [
                        {"id": "b-pl-1", "name": "Shared Playlist", "owner": "command-menu-b"},
                    ]}
                else:
                    response["playlists"] = {"playlist": [
                        {"id": "pl-1", "name": "Late Night", "owner": "loading-test"},
                        {"id": "pl-2", "name": "Focus", "owner": "other-user"},
                    ]}
            elif endpoint == "/rest/search3.view":
                user = qs.get("u", [""])[0]
                query = qs.get("query", [""])[0].lower()
                if user == "command-menu-a":
                    prefix, label = "a", "A"
                elif user == "command-menu-b":
                    prefix, label = "b", "B"
                else:
                    prefix, label = None, None
                if prefix is not None:
                    result = {}
                    if "shared" in query or "artist" in query:
                        result["artist"] = [{"id": f"{prefix}-artist-1", "name": "Shared Artist"}]
                    if "shared" in query or "album" in query:
                        result["album"] = [{"id": f"{prefix}-album-1", "name": "Shared Album", "artist": f"Artist {label}"}]
                    if "shared" in query or "song" in query:
                        result["song"] = [{"id": f"{prefix}-song-1", "title": "Shared Song", "artist": f"Artist {label}"}]
                    response["searchResult3"] = result
            self.reply(json.dumps({"subsonic-response": response}), "application/json")
            return
        if len(parts) != 2 or parts[0] not in self.renderers:
            self.send_error(404)
            return
        mode, endpoint = parts
        if endpoint == "counts":
            self.reply(json.dumps(self.renderers[mode].counts()), "application/json")
        elif endpoint == "tick":
            ms = float(parse_qs(parsed.query).get("ms", ["1000"])[0])
            self.renderers[mode].tick(ms / 1000.0)
            self.reply("{}", "application/json")
        elif endpoint == "release":
            self.renderers[mode].release_gate()
            self.reply("{}", "application/json")
        elif endpoint == "advance" and mode in {"handoff", "stopped-handoff"}:
            self.renderers[mode].advance(playing=mode == "handoff")
            self.reply("{}", "application/json")
        elif endpoint == "stall" and mode == "stopped-handoff":
            self.renderers[mode].stall()
            self.reply("{}", "application/json")
        elif endpoint == "freeze" and mode in SILENT_STALL_CASES:
            qs = parse_qs(parsed.query)
            state = qs.get("state", ["PLAYING"])[0]
            clear_uri = qs.get("clear_uri", ["0"])[0] == "1"
            self.reply(json.dumps(self.renderers[mode].freeze(state=state, clear_uri=clear_uri)), "application/json")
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
        length = int(self.headers["Content-Length"])
        body = self.rfile.read(length)
        if len(body) < length:
            return  # A superseded command may disconnect while sending its body.
        doc = ET.fromstring(body)
        fields = {element.tag.rsplit("}", 1)[-1]: element.text for element in doc.iter()}
        (wait_kind, delay), response = self.renderers[mode].command(mode, action, fields)
        if wait_kind == "sleep":
            time.sleep(delay)
        elif wait_kind == "gate":
            self.renderers[mode].wait_gate(delay)
        elif wait_kind == "stream-stall":
            self.renderers[mode].open_stalled_stream(delay)
        elif wait_kind == "stream-drop":
            self.renderers[mode].drop_stream(delay)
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
        lull = struct.pack("<hh", 1_200, -1_200) * 4_000
        audio.writeframes(quiet + pulse + quiet + lull)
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
            sys.exit(subprocess.call([sys.argv[1], address, str(audio), *sys.argv[2:]]))
