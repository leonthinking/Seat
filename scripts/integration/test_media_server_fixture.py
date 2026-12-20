"""Offline checks for the protocol doubles, with no sockets, FFmpeg or containers."""
from io import BytesIO
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest

from media_server_fixture import Catalog, Handler, PLAYABLE, TOKEN, byte_range


class MediaServerFixtureTests(unittest.TestCase):
    def test_single_range_handles_probes_seeks_suffixes_and_invalid_ranges(self):
        for header, expected in ((None, (0, 9)), ("bytes=0-1", (0, 1)), ("bytes=3-", (3, 9)),
                                 ("bytes=-3", (7, 9)), ("bytes=1-20", (1, 9)), ("bytes=-99", (0, 9))):
            with self.subTest(header=header):
                self.assertEqual(byte_range(header, 10), expected)
        for header in ("bytes=-", "bytes=-0", "bytes=10-", "bytes=4-3", "bytes=1-2,3-4", "bad"):
            with self.subTest(header=header), self.assertRaises(ValueError):
                byte_range(header, 10)

    def test_http_response_headers_match_bytes_and_only_successful_get_counts(self):
        with tempfile.TemporaryDirectory() as directory:
            media = Path(directory)
            (media / "101.mp4").write_bytes(b"abcdefgh")
            catalog = Catalog("plex")
            for method, requested, status, content_range, payload in (
                ("HEAD", "bytes=0-1", 206, "bytes 0-1/8", b""),
                ("GET", "bytes=8-", 416, "bytes */8", b""),
                ("GET", "bytes=3-5", 206, "bytes 3-5/8", b"def"),
            ):
                handler = Handler.__new__(Handler)
                handler.server = SimpleNamespace(catalog=catalog, directory=media, paced=False)
                handler.command, handler.headers, handler.wfile = method, {"Range": requested}, BytesIO()
                handler.request_version = "HTTP/1.1"
                handler.requestline = f"{method} / HTTP/1.1"
                handler.stream("101")
                headers, body = handler.wfile.getvalue().split(b"\r\n\r\n")
                self.assertIn(str(status).encode(), headers.splitlines()[0])
                self.assertIn(f"Content-Range: {content_range}".encode(), headers)
                self.assertEqual(body, payload)
            self.assertEqual(catalog.streams, ["101"])
            self.assertEqual(catalog.bytes_sent["101"], 3)

    def test_plex_uses_headers_only_and_reports_milliseconds_per_episode(self):
        catalog = Catalog("plex")
        headers = {"X-Plex-Token": TOKEN, "X-Plex-Client-Identifier": "test", "Accept": "application/json"}
        self.assertEqual(catalog.plex("GET", "/", {}, {"X-Plex-Token": TOKEN}, {}), 401)
        self.assertEqual(catalog.plex("GET", "/", dict(headers, Authorization=TOKEN), {}, {}), 401)
        self.assertEqual(catalog.plex("GET", "/", headers, {"X-Plex-Token": TOKEN}, {}), 401)
        parts = [catalog.plex_item(key)["Media"][0]["Part"][0]["key"] for key in PLAYABLE]
        self.assertEqual([catalog.plex("GET", part, headers, {}, {}) for part in parts], list(PLAYABLE))
        data = dict(key="/library/metadata/211", ratingKey="211", time="1234", state="stopped")
        self.assertEqual(catalog.plex("POST", "/:/timeline", headers, data, {}), 204)
        self.assertEqual(catalog.ticks["211"], 12_340_000)
        self.assertEqual(catalog.plex_item("211")["viewOffset"], 1234)
        self.assertEqual(catalog.plex_item("212")["viewOffset"], 0)

    def test_nas_doubles_cover_different_discovery_and_stream_contracts(self):
        fnos, zspace, ugreen = (Catalog(kind) for kind in ("fnos", "zspace", "ugreen"))
        headers = {"X-Emby-Token": TOKEN}
        self.assertEqual(fnos.nas("GET", "/Users/viewer/Views", headers, {}, {}), 401)
        headers["X-Emby-Authorization"] = f'MediaBrowser Token="{TOKEN}"'
        self.assertEqual(fnos.nas("POST", "/Items/211/PlaybackInfo", headers, {}, {}), 404)
        self.assertEqual(fnos.nas("GET", "/Shows/201/Episodes", headers, {}, {}), 404)
        page = "/Users/viewer/Items"
        episodes = fnos.nas("GET", page, headers, dict(ParentId="210", IncludeItemTypes="Episode"), {})
        self.assertEqual([row["Id"] for row in episodes["Items"]], ["211", "212"])
        mixed = zspace.nas("GET", page, headers, dict(ParentId="2", IncludeItemTypes="Series"), {})
        self.assertEqual([row["Type"] for row in mixed["Items"]], ["Series", "Season", "Episode", "Episode"])
        login = ugreen.nas("POST", "/Users/AuthenticateByName", headers, {}, dict(Username="fixture", Pw=""))
        self.assertEqual(login, dict(AccessToken=TOKEN, UserId="viewer"))
        self.assertEqual(ugreen.nas_item("211")["MediaSources"][0]["Path"], "/emby/original/211.bin")
        self.assertEqual(ugreen.nas("GET", "/original/211.bin", headers, {}, {}), 401)
        self.assertEqual(ugreen.nas("GET", "/original/211.bin", {}, dict(api_key=TOKEN), {}), "211")
        body = dict(ItemId="211", MediaSourceId="8212", PositionTicks=12_345_678)
        self.assertEqual(ugreen.nas("POST", "/Sessions/Playing/Stopped", headers, {}, body), 400)
        body["MediaSourceId"] = "8211"
        self.assertEqual(ugreen.nas("POST", "/Sessions/Playing/Stopped", headers, {}, body), 204)
        self.assertEqual(ugreen.nas_item("211")["UserData"]["PlaybackPositionTicks"], 12_345_678)
        self.assertEqual(ugreen.nas_item("212")["UserData"]["PlaybackPositionTicks"], 0)

    def test_ugreen_favorites_and_watched_state_are_reversible_and_scoped(self):
        catalog = Catalog("ugreen")
        headers = {"X-Emby-Token": TOKEN}
        for resource, field in (("FavoriteItems", "IsFavorite"), ("PlayedItems", "Played")):
            path = "/Users/viewer/" + resource + "/101"
            self.assertEqual(catalog.nas("POST", path, {}, {}, {}), 401)
            self.assertEqual(catalog.nas("POST", path, headers, {}, {}), 204)
            self.assertTrue(catalog.nas_item("101")["UserData"][field])
            self.assertFalse(catalog.nas_item("201")["UserData"][field])
            self.assertEqual(catalog.nas("DELETE", path, headers, {}, {}), 204)
            self.assertFalse(catalog.nas_item("101")["UserData"][field])

    def test_transport_requires_distinct_bytes_for_every_play_and_reopen(self):
        catalog = Catalog("plex")
        for key in ("101", "101", "101", "101", "211", "211", "212", "212"):
            catalog.streams.append(key)
            catalog.bytes_sent[key] += 1000
            catalog.ticks[key] += 1
            catalog.stop(key)
        catalog.validate_transport()
        catalog.streams[-1] = "211"  # Still covers all three IDs, but reopens the wrong episode.
        with self.assertRaises(RuntimeError):
            catalog.validate_transport()
        catalog.streams.pop()
        with self.assertRaises(RuntimeError):
            catalog.validate_transport()


if __name__ == "__main__":
    unittest.main()
