#!/usr/bin/env python3
"""Offline Plex and NAS protocol doubles. No account, container or external network.

python3 -B scripts/integration/media_server_fixture.py --serve plex
python3 -B scripts/integration/media_server_fixture.py --probe .build/debug/SeatProbe

Paste the printed loopback URL into Seat. Use manual token "seat-fixture" for
Plex, or user "fixture" and a blank password for fnos, zspace and ugreen.
Use a disposable profile for manual checks. Ctrl+C stops the foreground server.
Both modes use full loopback speed by default. Add --paced for a 100 Mbit/s link.
The probe checks libmpv and AVPlayer with one shared movie bookmark, then plays
two episodes and verifies that each decoder reopens the correct stream.
UGREEN also checks reversible favorite and watched changes in memory.
"""
from __future__ import annotations

import argparse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import signal
import subprocess
import tempfile
from threading import Event, Thread
from time import sleep
from urllib.parse import parse_qsl, urlsplit

from common import RUNTIME, write_private

PREFIX = {"plex": "/plex", "fnos": "", "zspace": "/emby", "ugreen": "/emby"}
TOKEN = "seat-fixture"
DURATION = 160
NAMES = {"101": "合成影片", "201": "合成剧集", "210": "第一季", "211": "第一集", "212": "第二集"}
TYPES = {"101": "Movie", "201": "Series", "210": "Season", "211": "Episode", "212": "Episode"}
SECTIONS = {"1": "测试电影", "2": "测试剧集"}
PLAYABLE = ("101", "211", "212")


def generate(directory, *, durations=None):
    # Distinct hue and audio frequency let a human distinguish playback targets.
    for index, key in enumerate(PLAYABLE):
        duration = (durations or {}).get(key, DURATION)
        subprocess.run([
            "ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
            f"testsrc=size=640x360:rate=15:duration={duration},format=yuv420p,hue=h={index * 100}",
            "-f", "lavfi", "-i", f"sine=frequency={440 + index * 110}:sample_rate=48000:duration={duration}",
            "-c:v", "libx264", "-preset", "ultrafast", "-crf", "26", "-g", "30", "-movflags", "+faststart",
            "-c:a", "aac", "-b:a", "64k", str(directory / f"{key}.mp4"),
        ], check=True)
    subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", str(directory / "101.mp4"),
                    "-frames:v", "1", str(directory / "art.jpg")], check=True)


def byte_range(header, length):
    if header is None:
        return 0, length - 1
    match = re.fullmatch(r"bytes=(\d{0,18})-(\d{0,18})", header)
    if not match or not any(match.groups()):
        raise ValueError("Invalid range")
    low, high = match.groups()
    start = int(low) if low else max(0, length - int(high))
    end = min(length - 1, int(high)) if low and high else length - 1
    if start > end:
        raise ValueError("Unsatisfiable range")
    return start, end


class Catalog:
    def __init__(self, kind):
        self.kind = kind
        self.prefix = PREFIX[kind]
        self.ticks = dict.fromkeys(PLAYABLE, 0)
        self.watched = set()
        self.favorites = set()
        self.streams = []
        self.stops = []
        self.stream_boundaries = []
        self.bytes_sent = dict.fromkeys(PLAYABLE, 0)

    def stop(self, key):
        self.stops.append(key)
        self.stream_boundaries.append(len(self.streams))

    def validate_transport(self):
        # Each first play and each new decoder after a stop must request its own bytes.
        if self.stops != ["101", "101", "101", "101", "211", "211", "212", "212"]:
            raise RuntimeError(f"{self.kind} did not stop both movie engines and both episodes twice")
        start = 0
        for key, end in zip(self.stops, self.stream_boundaries):
            if set(self.streams[start:end]) != {key} or self.ticks[key] <= 0 or self.bytes_sent[key] <= 0:
                raise RuntimeError(f"{self.kind} failed to fetch and resume the expected media")
            start = end

    def plex_item(self, key):
        route = f"/library/metadata/{key}"
        item = dict(ratingKey=key, title=NAMES[key], librarySectionID=1 if key == "101" else 2,
                    type="show" if key == "201" else TYPES[key].lower(), thumb=f"{route}/thumb/1",
                    art=f"{route}/art/1", year=2026, addedAt=1770000000, summary="Seat 合成媒体测试")
        if key == "210":
            item.update(index=1, parentRatingKey="201")
        if key in ("211", "212"):
            item.update(index=int(key[-1]), parentIndex=1, parentRatingKey="210",
                        grandparentRatingKey="201", grandparentTitle=NAMES["201"])
        if key in PLAYABLE:
            part = dict(id=int("9" + key), key=f"/library/parts/9{key}/1/file.mp4", container="mp4")
            item.update(duration=DURATION * 1000, viewOffset=self.ticks[key] // 10000,
                        viewCount=int(key in self.watched),
                        Media=[dict(id=int("8" + key), container="mp4", width=640, height=360,
                                    videoCodec="h264", audioCodec="aac", Part=[part])])
        return item

    def plex(self, method, path, headers, params, body):
        if path == "/identity" and not headers.get("X-Plex-Token"):
            return {"MediaContainer": {"machineIdentifier": "local-fixture"}}
        if (headers.get("X-Plex-Token") != TOKEN or not headers.get("X-Plex-Client-Identifier")
                or headers.get("X-Emby-Token") or headers.get("Authorization") or "X-Plex-Token" in params):
            return 401
        for key in PLAYABLE:
            if path == f"/library/parts/9{key}/1/file.mp4":
                return key
        if headers.get("Accept") != "application/json":
            return 406
        if path == "/":
            return {"MediaContainer": dict(friendlyName="Seat Plex", machineIdentifier="local-fixture")}
        if path == "/library/sections":
            sections = [dict(key=key, title=name, type="movie" if key == "1" else "show")
                        for key, name in SECTIONS.items()]
            return {"MediaContainer": dict(size=len(sections), Directory=sections)}
        if method == "POST" and path == "/:/timeline":
            key = params["ratingKey"]
            if key not in PLAYABLE or params.get("key") != f"/library/metadata/{key}":
                return 400
            self.ticks[key] = int(params["time"]) * 10000
            if params["state"] == "stopped":
                self.stop(key)
            return 204
        if method == "PUT" and path in ("/:/scrobble", "/:/unscrobble"):
            (self.watched.add if path == "/:/scrobble" else self.watched.discard)(params["key"])
            return 204
        if re.fullmatch(r"/library/metadata/\d+/(thumb|art)/1", path):
            return "art"
        lists = {
            "/library/sections/1/all": ["101"], "/library/sections/2/all": ["201"],
            "/library/metadata/201/children": ["210"], "/library/metadata/201/allLeaves": ["211", "212"],
            "/library/metadata/210/children": ["211", "212"],
            "/hubs/sections/1/continueWatching/items": ["101"] if self.ticks["101"] else [],
            "/hubs/sections/2/continueWatching/items": [key for key in ("211", "212") if self.ticks[key]],
        }
        if path in lists:
            keys = lists[path]
            start, size = int(params["X-Plex-Container-Start"]), int(params["X-Plex-Container-Size"])
        elif match := re.fullmatch("/library/metadata/([0-9]+)", path):
            keys, start, size = [match[1]], 0, 1
        else:
            return 404
        rows = [self.plex_item(key) for key in keys[start:start + size]]
        return {"MediaContainer": dict(size=len(rows), offset=start, totalSize=len(keys), Metadata=rows)}

    def nas_item(self, key):
        item = dict(Id=key, Name=NAMES[key], Type=TYPES[key], Overview="Seat 合成媒体测试",
                    ProductionYear=2026, DateCreated="2026-02-01T00:00:00Z",
                    UserData=dict(PlaybackPositionTicks=self.ticks.get(key, 0), Played=key in self.watched,
                                  PlayCount=int(key in self.watched), IsFavorite=key in self.favorites),
                    ImageTags={"Primary": "1"}, BackdropImageTags=["1"])
        if key == "210":
            item.update(IndexNumber=1, SeriesId="201", ParentId="201")
        if key in ("211", "212"):
            item.update(SeriesId="201", ParentId="210", SeasonId="210", ParentIndexNumber=1,
                        IndexNumber=int(key[-1]), SeriesName=NAMES["201"])
        if key in PLAYABLE:
            streams = [dict(Type="Video", Codec="h264", Width=640, Height=360), dict(Type="Audio", Codec="aac")]
            source = dict(Id="8" + key, Container="mp4", SupportsDirectPlay=True, MediaStreams=streams)
            if self.kind == "ugreen":
                source.update(Path=f"/emby/original/{key}.bin", Protocol="Http")
            item.update(RunTimeTicks=DURATION * 10_000_000, MediaSources=[source])
        return item

    def nas(self, method, path, headers, params, body):
        identification = headers.get("X-Emby-Authorization", "")
        if method == "POST" and path == "/Users/AuthenticateByName":
            if body != {"Username": "fixture", "Pw": ""} or not identification.startswith("MediaBrowser "):
                return 401
            if self.kind == "ugreen":
                return dict(AccessToken=TOKEN, UserId="viewer")
            return dict(AccessToken=TOKEN, User={"Id": "viewer", "Name": "fixture"})
        if self.kind == "ugreen" and (match := re.fullmatch(r"/original/(\d+)\.bin", path)):
            return match[1] if params.get("api_key") == TOKEN else 401
        if headers.get("X-Emby-Token") != TOKEN or (self.kind == "fnos" and f'Token="{TOKEN}"' not in identification):
            return 401
        if self.kind == "ugreen" and method in ("POST", "DELETE"):
            if match := re.fullmatch("/Users/viewer/(FavoriteItems|PlayedItems)/(101|201)", path):
                state = self.favorites if match[1] == "FavoriteItems" else self.watched
                (state.add if method == "POST" else state.discard)(match[2])
                return 204
        if path == "/Users/viewer/Views":
            return {"Items": [dict(Id=k, Name=v, CollectionType="movies" if k == "1" else "tvshows")
                              for k, v in SECTIONS.items()]}
        if match := re.fullmatch("/Users/viewer/Items/([0-9]+)", path):
            return self.nas_item(match[1])
        if re.fullmatch(r"/Items/\d+/Images/(Primary|Backdrop)(/0)?", path):
            return "art"
        if method == "POST" and (match := re.fullmatch(r"/Items/(\d+)/PlaybackInfo", path)):
            if self.kind == "fnos":
                return 404  # Exercise the fallback to the selected item's details.
            return dict(MediaSources=self.nas_item(match[1])["MediaSources"], PlaySessionId="fixture-session")
        if self.kind != "ugreen" and (match := re.fullmatch(r"/Videos/(\d+)/stream", path)):
            if params.get("MediaSourceId") == "8" + match[1] and params.get("Static", "").lower() == "true":
                return match[1]
            return 400
        if method == "POST" and path in ("/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"):
            key = body["ItemId"]
            if key not in PLAYABLE or body["MediaSourceId"] != "8" + key:
                return 400
            self.ticks[key] = body["PositionTicks"]
            if path.endswith("/Stopped"):
                self.stop(key)
            return 204
        if path == "/Users/viewer/Items":
            keys = {"1": ["101"], "2": ["201"], "201": ["210", "211", "212"],
                    "210": ["211", "212"]}[params["ParentId"]]
            if self.kind == "zspace" and params["ParentId"] == "2":
                keys = ["201", "210", "211", "212"]  # This service can ignore the type filter.
            else:
                keys = [key for key in keys if TYPES[key] in params["IncludeItemTypes"].split(",")]
        elif self.kind != "fnos" and path == "/Shows/201/Seasons":
            keys = ["210"]
        elif self.kind != "fnos" and path == "/Shows/201/Episodes":
            keys = ["211", "212"] if params.get("SeasonId", "210") == "210" else []
        else:
            return 404
        start, count = int(params.get("StartIndex", 0)), int(params.get("Limit", 100))
        return dict(Items=[self.nas_item(key) for key in keys[start:start + count]],
                    TotalRecordCount=len(keys), StartIndex=start)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Even fixture credentials do not belong in logs.

    def handle_request(self):
        catalog = self.server.catalog
        target = urlsplit(self.path)
        if not target.path.startswith(catalog.prefix + "/"):
            return self.send_error(404)
        path = target.path[len(catalog.prefix):]
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 <= size <= 65536:
                return self.send_error(413)
            body = json.loads(self.rfile.read(size)) if size else {}
            route = catalog.plex if catalog.kind == "plex" else catalog.nas
            result = route(self.command, path, self.headers, dict(parse_qsl(target.query)), body)
        except (KeyError, ValueError, TypeError, IndexError):
            return self.send_error(400)
        if isinstance(result, int):
            self.send_response(result)
            self.send_header("Content-Length", "0")
            self.end_headers()
        elif result in PLAYABLE or result == "art":
            self.stream(result)
        else:
            data = json.dumps(result).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(data)

    do_GET = do_HEAD = do_POST = do_PUT = do_DELETE = handle_request

    def stream(self, key):
        image = key == "art"
        media = self.server.directory / ("art.jpg" if image else f"{key}.mp4")
        length = media.stat().st_size
        header = self.headers.get("Range")
        try:
            first, last = byte_range(header, length)
        except ValueError:
            self.send_response(416)
            self.send_header("Content-Range", f"bytes */{length}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(206 if header else 200)
        self.send_header("Content-Type", "image/jpeg" if image else "video/mp4")
        self.send_header("Content-Length", str(last - first + 1))
        self.send_header("Accept-Ranges", "bytes")
        if header:
            self.send_header("Content-Range", f"bytes {first}-{last}/{length}")
        self.end_headers()
        if self.command == "HEAD":
            return
        try:
            with media.open("rb") as source:
                source.seek(first)
                offset = first
                while offset <= last:
                    data = source.read(min(65536, last - offset + 1))
                    if not data:
                        break
                    self.wfile.write(data)
                    if not image:
                        if offset == first:
                            self.server.catalog.streams.append(key)
                        self.server.catalog.bytes_sent[key] += len(data)
                    offset += len(data)
                    if self.server.paced:  # About 100 Mbit/s.
                        sleep(0.005)
        except (BrokenPipeError, ConnectionResetError):
            pass  # The decoder may cancel a read when it seeks.


@contextmanager
def serve(kind, directory, paced=False, *, catalog_type=Catalog):
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.catalog = catalog_type(kind)
        server.directory = directory
        server.paced = paced
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server.catalog, f"http://127.0.0.1:{server.server_port}{server.catalog.prefix}"
        finally:
            server.shutdown()
            thread.join()


def verify(probe, directory, reports, kind, paced):
    with serve(kind, directory, paced) as (catalog, address):
        config = directory / f"{kind}.json"
        write_private(config, dict(kind=kind, address=address, username="fixture",
                                   password=TOKEN if kind == "plex" else "", compatibilityMode=False))
        operations = [("inventory", [])]
        if kind == "ugreen":
            operations.append(("user-state", ["101", "201"]))
        operations.extend([("play-local", ["101"]), ("play", ["101"]), ("series-play", ["201"])])
        try:
            for operation, arguments in operations:
                report = reports / f"{kind}-{operation}.json"
                saved = catalog.ticks["101"] / 10_000_000
                subprocess.run([probe, "--server", operation, config, report, *arguments], check=True, timeout=240)
                result = json.loads(report.read_text())
                if not result["success"]:
                    raise RuntimeError(f"{kind} {operation} failed")
                if operation == "inventory":
                    rows = [[(item["id"], item["type"]) for item in library["items"]]
                            for library in result["libraries"]]
                    if rows != [[("101", "Movie")], [("201", "Series")]]:
                        raise RuntimeError(f"{kind} returned unexpected top-level items")
                if operation == "user-state" and (catalog.favorites or catalog.watched):
                    raise RuntimeError("UGREEN state was not restored")
                if operation == "play" and (saved <= 0 or abs(result["originalSeconds"] - saved) > 0.01):
                    raise RuntimeError(f"{kind} did not carry the libmpv bookmark into AVPlayer")
                print(f"{kind} {operation} passed", flush=True)
            catalog.validate_transport()
        finally:
            write_private(reports / f"{kind}-transport.json",
                          dict(streams=catalog.streams, stops=catalog.stops, streamBoundaries=catalog.stream_boundaries,
                               bytesSent=catalog.bytes_sent, finalTicks=catalog.ticks))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--serve", choices=PREFIX, help="Run a foreground fixture until Ctrl+C")
    mode.add_argument("--probe", type=Path, help="Run SeatProbe inventory, movie and two-episode checks")
    parser.add_argument("--paced", action="store_true", help="Simulate a 100 Mbit/s NAS link")
    options = parser.parse_args()
    RUNTIME.mkdir(mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="fixture-data-", dir=RUNTIME) as temporary:
        directory = Path(temporary)
        generate(directory)
        if options.serve:
            with serve(options.serve, directory, options.paced) as (_, address):
                print(f"{options.serve}: {address}", flush=True)
                try:
                    Event().wait()
                except KeyboardInterrupt:
                    pass
        else:
            reports = Path(tempfile.mkdtemp(prefix="fixture-results-", dir=RUNTIME))
            print(f"Synthetic reports: {reports}", flush=True)
            for kind in PREFIX:
                verify(options.probe.resolve(), directory, reports, kind, options.paced)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    main()
