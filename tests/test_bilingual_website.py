import hashlib
from html.parser import HTMLParser
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from unittest import mock
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / "website"
GENERATOR = ROOT / "scripts/build-website.py"
ROUTES = {"zh-CN": "/", "en": "/en/"}
PUBLIC_ORIGIN = "https://seat-mac.vercel.app"
REPOSITORY = "https://github.com/leonthinking/Seat"
SNAPSHOT = ROOT / "scripts/website-release.json"
published = json.loads(SNAPSHOT.read_text(encoding="utf-8"))
TAG = published["tag"]
RELEASE = REPOSITORY + "/releases/tag/" + TAG
LEGACY_INSTALLERS = {
    "v0.1.0": "SeatSix-0.1.0-universal.dmg",
    "v0.1.1": "Seat-0.1.1-universal.dmg",
    "v0.1.2": "Seat-0.1.2-universal.dmg",
}
FILENAME = LEGACY_INSTALLERS.get(TAG, f"Seat-{TAG[1:]}-arm64.dmg")
DMG = f"{REPOSITORY}/releases/download/{TAG}/{FILENAME}"
DIGEST = published["sha256"]
spec = importlib.util.spec_from_file_location("website", GENERATOR)
website = importlib.util.module_from_spec(spec)
spec.loader.exec_module(website)


class Page(HTMLParser):
    def __init__(self, route):
        super().__init__()
        self.elements = []
        self.words = []
        self.in_install_steps = False
        self.step_links = []
        self.feed((SITE / route.lstrip("/") / "index.html").read_text(encoding="utf-8"))
        self.close()

    def handle_starttag(self, tag, attrs):
        element = dict(attrs)
        self.elements.append((tag, element))
        if tag == "ol" and "install-steps" in element.get("class", "").split():
            self.in_install_steps = True
        elif self.in_install_steps and tag == "li":
            self.step_links.append([])
        elif self.in_install_steps and tag == "a":
            self.step_links[-1].append(element["href"])

    def handle_endtag(self, tag):
        if tag == "ol":
            self.in_install_steps = False

    def handle_data(self, data):
        self.words.append(data)

    def find(self, tag, **attrs):
        return [element for name, element in self.elements
                if name == tag and all(element.get(key) == value for key, value in attrs.items())]


class BilingualWebsiteTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pages = {lang: Page(route) for lang, route in ROUTES.items()}

    def test_language_navigation_and_search_alternates(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                self.assertEqual([e["lang"] for e in page.find("html")], [lang])
                alternates = page.find("link", rel="alternate")
                self.assertCountEqual([(e["hreflang"], e["href"]) for e in alternates],
                                      [(key, PUBLIC_ORIGIN + path) for key, path in
                                       {**ROUTES, "x-default": "/"}.items()])
                switches = [e for e in page.find("a") if "hreflang" in e]
                self.assertCountEqual([(e["hreflang"], e["href"]) for e in switches], ROUTES.items())
                self.assertEqual([e["hreflang"] for e in switches if e.get("aria-current") == "page"],
                                 [lang])
                self.assertEqual([e["lang"] for e in switches], [e["hreflang"] for e in switches])

    def test_canonical_and_share_metadata_use_public_language_route(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                canonical = PUBLIC_ORIGIN + ROUTES[lang]
                self.assertEqual([e["href"] for e in page.find("link", rel="canonical")], [canonical])
                self.assertEqual([e["content"] for e in page.find("meta", property="og:url")], [canonical])
                image, = page.find("meta", property="og:image")
                url = urlsplit(image["content"])
                self.assertEqual((url.scheme, url.netloc), ("https", urlsplit(PUBLIC_ORIGIN).netloc))
                self.assertTrue((SITE / url.path.lstrip("/")).is_file(), url.path)

    def test_legacy_host_redirect_preserves_path_and_query(self):
        rules = json.loads((SITE / "vercel.json").read_text(encoding="utf-8"))["redirects"]
        # The wildcard does not match the two public paths ending in a slash.
        self.assertEqual(rules, [{
            "source": route,
            "has": [{"type": "host", "value": r"seatsix-mac\.vercel\.app"}],
            "destination": PUBLIC_ORIGIN + route,
            "permanent": True,
        } for route in ("/", "/en/", "/:path*")])

    def test_download_checksum_and_localized_signing_instructions(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                links = {e["href"] for e in page.find("a")}
                self.assertTrue({REPOSITORY, RELEASE, DMG, DMG + ".sha256", f"{REPOSITORY}/blob/{TAG}/LICENSE"} <= links)
                # A secondary link must not silently send visitors to a previous build.
                downloads = {url for url in links if url.startswith(f"{REPOSITORY}/releases/download/")}
                self.assertEqual(downloads, {DMG, DMG + ".sha256"})
                primary = [e["href"] for e in page.find("a") if "button-primary" in e.get("class", "").split()]
                self.assertEqual(primary, [DMG, DMG])
                self.assertTrue(page.step_links)
                self.assertIn(DMG, page.step_links[0])
                support_locale = "en-us" if lang == "en" else "zh-cn"
                self.assertIn(f"https://support.apple.com/{support_locale}/102445", links)
                text = " ".join(page.words)
                for word in (DIGEST, "ad-hoc", "Apple Silicon", "macOS 14", "GPL-3.0-or-later",
                             f"shasum -a 256 -c {FILENAME}.sha256"):
                    self.assertIn(word, text)
                if not FILENAME.endswith("-universal.dmg"):
                    self.assertNotIn(f"{REPOSITORY}/releases/tag/v0.1.2", links)
                    self.assertNotIn("Intel", text)
                disclosure = "not been notarized" if lang == "en" else "未经 Apple 公证"
                self.assertIn(disclosure, text)

    def test_seat_brand_and_version_match_the_published_download(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                self.assertEqual(page.words.count("Seat"), 2)
                titles = [e["content"] for e in page.find("meta", property="og:title")]
                self.assertEqual(len(titles), 1)
                self.assertTrue(titles[0].startswith("Seat · "))
                self.assertIn(TAG, page.words)
                self.assertNotIn("SeatSix", " ".join(page.words))
                self.assertTrue(all("leonthinking/SeatSix" not in a["href"] for a in page.find("a")))
                self.assertRegex(DIGEST, r"^[0-9a-f]{64}$")

    def test_public_manifest_includes_complete_website(self):
        paths = set((ROOT / "scripts/export-public-source.files").read_text().splitlines())
        self.assertTrue({"scripts/build-website.py", "scripts/website-release.json",
                         "tests/test_bilingual_website.py", "tests/test_website_browser.cjs"} <= paths)
        site = {"website" + route + "index.html" for route in ROUTES.values()}
        site.add("website/vercel.json")
        site.update("website" + path for path in website.ASSETS)
        self.assertEqual({path for path in paths if path.startswith("website/")}, site)

    def test_ticket_icon_matches_app_and_both_language_pages(self):
        mark = (SITE / "assets/mark.png").read_bytes()
        self.assertEqual(mark, (ROOT / "Sources/SeatApp/Resources/SeatMark.png").read_bytes())
        url = "/assets/mark.png?v=" + hashlib.sha256(mark).hexdigest()[:12]
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                self.assertEqual([e["href"] for e in page.find("link", rel="icon")], [url])
                self.assertEqual(len(page.find("img", src=url)), 2)

    def test_current_site_only_presents_seat_and_apple_silicon(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                html = (SITE / ROUTES[lang].lstrip("/") / "index.html").read_text()
                for old in ("SeatSix", "Intel", "v0.1.2", 'class="upgrade"', 'class="first-links"'):
                    self.assertNotIn(old, html)
                hero = html.split('id="home"')[1].split('</section>')[0]
                self.assertIn(f'>{TAG}</a> · macOS 14+ · Apple Silicon</p>', hero)
                for word in ("公证", "notarized", "ad-hoc", "SHA-256", "macOS 15", "#install"):
                    self.assertNotIn(word, hero)
                self.assertNotIn("<video", html)
                self.assertNotIn('as="video"', html)
                self.assertTrue(page.find("img", src="/assets/library.webp", fetchpriority="high"))
                self.assertEqual(html.count('class="scene-frame"'), 3)

    def test_navigation_and_resources_resolve_without_private_endpoints(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                ids = [e["id"] for _, e in page.elements if "id" in e]
                self.assertEqual(len(ids), len(set(ids)))
                urls = [value for _, e in page.elements for key, value in e.items()
                        if key in ("href", "src")]
                self.assertTrue({"/assets/mark.png", "/assets/cinema.webp", "/assets/site.css"}
                                <= {urlsplit(value).path for value in urls})
                for value in urls:
                    url = urlsplit(value)
                    if url.netloc or url.scheme:
                        self.assertEqual(url.scheme, "https", value)
                        self.assertIn(url.netloc, {"github.com", "support.apple.com", urlsplit(PUBLIC_ORIGIN).netloc}, value)
                    if url.path and url.netloc in ("", urlsplit(PUBLIC_ORIGIN).netloc):
                        target = SITE / url.path.lstrip("/")
                        target = target / "index.html" if url.path.endswith("/") else target
                        self.assertTrue(target.is_file(), value)
                    if url.fragment and not url.path:
                        self.assertIn(url.fragment, ids, value)
                for _, element in page.elements:
                    for label in element.get("aria-labelledby", "").split():
                        self.assertIn(label, ids)

    def test_radio_controls_target_distinct_labeled_panels(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                radios = page.find("input", type="radio")
                self.assertCountEqual([r["id"] for r in radios], ["direct", "compatible"])
                self.assertEqual(len({r["name"] for r in radios}), 1)
                self.assertEqual([r["id"] for r in radios if "checked" in r], ["direct"])
                self.assertCountEqual([e["for"] for e in page.find("label")], [r["id"] for r in radios])
                for radio in radios:
                    panel_id = "panel-" + radio["id"]
                    self.assertEqual(radio["aria-controls"], panel_id)
                    panel, = page.find("section", id=panel_id)
                    self.assertTrue(page.find("h3", id=panel["aria-labelledby"]))

    def test_released_source_collapsed_install_help_and_feedback(self):
        for lang, page in self.pages.items():
            html = (SITE / ROUTES[lang].lstrip("/") / "index.html").read_text()
            install = html.split('id="install"')[1].split('</section>')[0]
            steps, help_items = install.split('<div class="install-help">')
            self.assertNotIn("<details", steps)
            self.assertIn(f'href="{DMG}"', steps)
            self.assertIn('href="#install"', html.split('class="main-nav"')[1].split("</nav>")[0])
            first, verify = help_items.split("<details>")[1:]
            self.assertEqual(help_items.count("<details"), 2)
            self.assertIn("verify the developer" if lang == "en" else "无法验证开发者", first.split("</summary>")[0])
            self.assertIn("ad-hoc", first)
            self.assertIn("https://support.apple.com/", first)
            self.assertIn(f'href="{DMG}.sha256"', verify)
            self.assertIn(DIGEST, verify)
            self.assertIn("OK", verify)
            self.assertIn("don’t open" if lang == "en" else "请勿打开", verify)
            for term in ("公证", "notarized", "ad-hoc", "SHA-256", DIGEST):
                self.assertNotIn(term, html.replace(help_items, ""))
            self.assertEqual(page.find("a", **{"class": "button button-secondary"})[0]["href"], "#servers")
            footer = html.split('<footer class="site-footer">')[1].split("</footer>")[0]
            self.assertIn(f'href="{REPOSITORY}/tree/{TAG}"', footer)
            self.assertIn(f'href="{DMG}"', footer)
            self.assertTrue(page.find("a", href=REPOSITORY + "/issues"))
            self.assertGreaterEqual(len(page.find("summary")), 4)

    def test_screenshots_have_local_fallbacks_and_real_dimensions(self):
        for page in self.pages.values():
            screens = page.find("a", **{"class": "screen-link"})
            self.assertEqual([link["href"] for link in screens],
                             [f"/assets/{name}.webp" for name in ("library", "detail", "series", "desert")])
            self.assertEqual([link["aria-current"] for link in screens], ["true", "false", "false", "false"])
            for link in screens:
                self.assertTrue(link["data-alt"].strip())
                self.assertIn(link["href"], website.ASSETS)
                data = (SITE / link["href"].lstrip("/")).read_bytes()
                self.assertEqual(self.webp_size(data), (int(link["data-width"]), int(link["data-height"])))
            self.assertTrue(page.find("img", src=screens[0]["href"], fetchpriority="high"))

    def test_server_choices_have_distinct_localized_instructions_and_login_images(self):
        keys = ["emby", "jellyfin", "plex", "fnos", "zspace", "ugreen", "kinoflow", "compatible"]
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                choices = [link for link in page.find("a") if "data-server" in link]
                self.assertEqual([x["data-server"] for x in choices], keys)
                self.assertEqual(len(page.find("article", **{"class": "connection"})), 8)
                html = (SITE / ROUTES[lang].lstrip("/") / "index.html").read_text()
                for choice in choices:
                    key = choice["data-server"]
                    self.assertEqual(choice["href"], "#connect-" + key)
                    self.assertEqual(choice["aria-controls"], "connect-" + key)
                    panel = html.split('id="connect-' + key + '"')[1].split('</article>')[0]
                    self.assertEqual(panel.count("<dd>"), 3)
                    self.assertIn("How to connect" if lang == "en" else "如何连接", panel)
                    self.assertIn('href="/assets/login-' + key + '.webp"', panel)
                    for phrase in {
                        "emby": ["transcoding" if lang == "en" else "转码权限"],
                        "jellyfin": ["reverse proxy" if lang == "en" else "反向代理"],
                        "plex": ["X-Plex-Token", "Plex Relay", "手动输入令牌"],
                        "fnos": ["8005"], "zspace": ["8021", "/emby"],
                        "ugreen": ["9443", "/emby", "Media Server" if lang == "en" else "媒体服务器"],
                        "kinoflow": ["HTTPS", "kinoflow.cn"], "compatible": ["添加媒体服务器", "服务器类型"]
                    }[key]:
                        self.assertIn(phrase, panel)
                self.assertIn('href="#servers"', html.split('class="main-nav"')[1].split("</nav>")[0])
                for text in ("SMB", "WebDAV", "添加媒体库", "Local Network" if lang == "en" else "本地网络"):
                    self.assertIn(text, html)
                for block in ('class="install-steps"', 'id="faq"'):
                    self.assertIn("macOS 15", html.split(block)[1].split('</section>')[0])
                self.assertNotIn("macOS 14", html.split('id="faq"')[1].split('</section>')[0])

    def test_feature_comparisons_fall_back_to_the_original_screenshots(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                html = (SITE / ROUTES[lang].lstrip("/") / "index.html").read_text()
                demo = html.split('id="playback"')[1].split("</section>")[0]
                self.assertIn("v0.1.4", demo)
                self.assertIn("v0.1.4", html.split('class="viewer"')[1])
                keys = ["subtitles", "timeline", "controls", "pip"]
                self.assertEqual([a["data-demo"] for a in page.find("a") if "data-demo" in a], keys)
                for key, files in zip(keys, [("original", "translated"), ("timeline",),
                                              ("play", "custom"), ("pip",)]):
                    panel = demo.split('id="demo-' + key + '"')[1].split("</article>")[0]
                    for name in files:
                        self.assertIn(f'href="/assets/{name}.webp"', panel)
                    self.assertIn(f'src="/assets/{files[-1]}.webp"', panel)
                    self.assertIn('loading="lazy"', panel)
                    self.assertEqual(panel.count('aria-current="true"'), int(len(files) > 1))
                self.assertIn("37", demo)
                for frame in [a for a in page.find("a") if "data-frame" in a]:
                    self.assertTrue(frame["data-alt"].strip())
                self.assertIn("默认自动连播" if lang == "zh-CN" else "Autoplay is on by default", html)
                self.assertIn("NAS 无需转码" if lang == "zh-CN" else "without transcoding", html)
                self.assertIn("macOS 15", demo.split('id="demo-subtitles"')[1].split("</article>")[0])

    def webp_size(self, data):
        # Opaque JPEG conversions have one image chunk. Window captures also contain alpha.
        if data[8:16] == b"WEBPVP8 ":
            chunk = int.from_bytes(data[16:20], "little")
            self.assertEqual(20 + chunk + chunk % 2, len(data), "Unexpected metadata after the image")
            return tuple(int.from_bytes(data[i:i+2], "little") & 0x3fff for i in (26, 28))
        self.assertEqual(data[8:16], b"WEBPVP8X")
        self.assertFalse(data[20] & 0x0c, "Remove EXIF and XMP metadata")
        return tuple(int.from_bytes(data[i:i+3], "little") + 1 for i in (24, 27))

    def test_native_capture_sizes_metadata_and_deployment_coverage(self):
        expected = {"library": (1607, 978), "detail": (1607, 978), "series": (1300, 870),
                    "desert": (2304, 1296),
                    "pip": (1300, 870), **dict.fromkeys(("original", "translated", "play", "custom", "timeline"),
                                                        (1120, 630))}
        for key in ("emby", "jellyfin", "plex", "fnos", "zspace", "ugreen", "kinoflow", "compatible"):
            expected["login-" + key] = (560, 630)
        hashes = set()
        for name, size in expected.items():
            url = "/assets/" + name + ".webp"
            with self.subTest(image=url):
                self.assertIn(url, website.ASSETS)
                data = (SITE / url.lstrip("/")).read_bytes()
                self.assertNotIn(hashlib.sha256(data).digest(), hashes)
                hashes.add(hashlib.sha256(data).digest())
                self.assertEqual(data[:4], b"RIFF")
                self.assertEqual(int.from_bytes(data[4:8], "little") + 8, len(data))
                self.assertEqual(self.webp_size(data), size)
                if name.startswith("login-") or name in ("library", "detail", "desert"):
                    self.assertEqual(data[8:16], b"WEBPVP8 ")
                else:
                    self.assertEqual(data[8:16], b"WEBPVP8X")
                for page in self.pages.values():
                    self.assertTrue(page.find("a", href=url))
                    for image in page.find("img", src=url):
                        self.assertTrue("alt" in image)
                        if "width" in image:
                            self.assertEqual((int(image["width"]), int(image["height"])), size)
        self.assertEqual(set(website.ASSETS), {"/robots.txt", "/sitemap.xml"} |
                         {"/assets/" + file.name for file in (SITE / "assets").iterdir() if file.is_file()})

    def test_discovery_files_advertise_only_public_routes(self):
        robots = (SITE / "robots.txt").read_text().splitlines()
        self.assertEqual(robots, ["User-agent: *", "Allow: /", f"Sitemap: {PUBLIC_ORIGIN}/sitemap.xml"])
        sitemap = ET.parse(SITE / "sitemap.xml")
        self.assertCountEqual([tag.text for tag in sitemap.findall(".//{http://www.sitemaps.org/schemas/sitemap/0.9}loc")],
                              [PUBLIC_ORIGIN + path for path in ROUTES.values()])
        self.assertTrue({"/robots.txt", "/sitemap.xml"} <= set(website.ASSETS))

    def test_story_closeups_download_and_privacy(self):
        for lang, page in self.pages.items():
            with self.subTest(lang=lang):
                html = (SITE / ROUTES[lang].lstrip("/") / "index.html").read_text()
                self.assertIn("午夜回声" if lang == "zh-CN" else "neon-lit", html)
                self.assertIn("1080p MKV", html)
                # The README gallery and the release-specific player captures have different origins.
                gallery, = page.find("figure", **{"class": "gallery"})
                self.assertIn("演示片库" if lang == "zh-CN" else "Demo library", gallery["aria-label"])
                self.assertNotIn("v0.1.4", gallery["aria-label"])
                viewer, = page.find("dialog")
                self.assertEqual(viewer["aria-label"], gallery["aria-label"])
                frames = page.find("a", **{"class": "still"})
                self.assertEqual([a["href"] for a in frames],
                                 [f"/assets/{key}.webp" for key in ("series", "detail", "desert")])
                for url in [a["href"] for a in frames]:
                    self.assertTrue(any(img["alt"] for img in page.find("img", src=url, loading="lazy")))
                dock, = page.find("a", **{"class": "dock"})
                self.assertEqual(dock["href"], DMG)
                self.assertIn("hidden", dock)
                self.assertTrue(dock["aria-label"])
                cards = html.split('class="demo-nav"')[1].split('</nav>')[0]
                for shot in ("translated", "timeline", "custom", "pip"):
                    self.assertIn(f'src="/assets/{shot}.webp"', cards)
                privacy = html.split('id="privacy"')[1].split('</section>')[0]
                self.assertIn(f'href="{REPOSITORY}/tree/{TAG}"', privacy)
                for phrase in (("本机", "默认关闭", "访问令牌", "观看进度", "100 条", "不会自动")
                               if lang == "zh-CN" else
                               ("on your Mac", "off by default", "access tokens", "progress", "100 redacted", "never attaches")):
                    self.assertIn(phrase, privacy)

    def test_language_switch_sections_and_responsive_navigation(self):
        for page in self.pages.values():
            self.assertEqual([e["id"] for e in page.find("section") if "mode-panel" not in e.get("class", "")],
                             ["home", "story", "servers", "playback", "modes", "privacy", "install", "faq"])
            self.assertTrue(page.find("script", src="/assets/site.js"))
        self.assertIn("/assets/site.js", website.ASSETS)
        css = (SITE / "assets/site.css").read_text()
        self.assertIn("@media (max-width: 45em)", css)
        self.assertIn("flex-wrap: wrap", css.split(".main-nav {")[1].split("}")[0])
        self.assertNotIn("overflow-x: hidden", css)

    def test_check_detects_stale_translation_without_writing(self):
        subprocess.run([sys.executable, GENERATOR, "--check"], check=True)
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "scripts").mkdir()
            script = shutil.copy2(GENERATOR, root / "scripts")
            shutil.copy2(SNAPSHOT, root / "scripts")
            (root / "website/assets").mkdir(parents=True)
            shutil.copy2(SITE / "assets/mark.png", root / "website/assets")
            subprocess.run([sys.executable, script], check=True)
            english = root / "website/en/index.html"
            english.write_text("stale", encoding="utf-8")
            check = subprocess.run([sys.executable, script, "--check"], capture_output=True, text=True)
            self.assertNotEqual(check.returncode, 0)
            self.assertIn("website/en/index.html", check.stderr)
            self.assertEqual(english.read_text(encoding="utf-8"), "stale")


class WebsiteReleaseTests(unittest.TestCase):
    def setUp(self):
        self.dmg = b"synthetic installer"
        self.sha = hashlib.sha256(self.dmg).hexdigest()
        self.configure_release(TAG, FILENAME)

    def configure_release(self, tag, name):
        self.url = f"{REPOSITORY}/releases/download/{tag}/{name}"
        self.checksum = f"{self.sha}  {name}\n".encode()
        self.metadata = {
            "tag_name": tag, "draft": False, "prerelease": False, "html_url": f"{REPOSITORY}/releases/tag/{tag}",
            "assets": [
                {"name": name + suffix, "state": "uploaded", "browser_download_url": self.url + suffix,
                 "digest": "sha256:" + hashlib.sha256(payload).hexdigest(), "size": len(payload)}
                for suffix, payload in [("", self.dmg), (".sha256", self.checksum)]
            ]
        }

    def fetch(self, url):
        return {website.LATEST: json.dumps(self.metadata).encode(),
                self.url: self.dmg, self.url + ".sha256": self.checksum}[url]

    def test_server_modes_and_features_follow_the_download_version(self):
        for lang in ROUTES:
            with self.subTest(lang=lang):
                for tag in [*LEGACY_INSTALLERS, "v0.1.3"]:
                    old = website.page(lang, website.Release(tag, self.sha), website.mark_url())
                    for unavailable in ("Plex", "KinoFlow", "⇧⌘A", "docs/media-servers.md"):
                        self.assertNotIn(unavailable, old)
                for tag in {"v0.1.4", TAG} - {*LEGACY_INSTALLERS, "v0.1.3"}:
                    html = website.page(lang, website.Release(tag, self.sha), website.mark_url())
                    self.assertNotIn('class="development"', html)
                    self.assertIn(f'href="{REPOSITORY}/blob/{tag}/docs/media-servers.md"', html)
                    groups = html.split('<dl class="server-groups">')[1].split('</dl>')[0]
                    both, direct = groups.split("</div>")[:2]
                    self.assertEqual(both.count("data-server="), 2)
                    self.assertEqual(direct.count("data-server="), 6)
                    self.assertIn("server transcoding" if lang == "en" else "服务器转码", both)
                    for name in ("Emby", "Jellyfin"):
                        self.assertIn(f">{name}</a>", both)
                        self.assertNotIn(f">{name}</a>", direct)
                    self.assertIn("Direct Play only" if lang == "en" else "仅支持原片直放", direct)
                    names = (("fnOS", "ZSpace", "UGREEN NAS", "Emby-compatible") if lang == "en"
                             else ("飞牛私有云", "极空间影视", "绿联云", "Emby 兼容"))
                    for name in ("Plex", "KinoFlow", *names):
                        self.assertIn(name, direct)
                        self.assertNotIn(name, both)
                    features = html.split('id="playback"')[1].split('id="install"')[0]
                    for word in ("Picture in Picture" if lang == "en" else "画中画",
                                 "PNG", "⇧⌘A", "macOS 15", "macOS 26",
                                 "off by default" if lang == "en" else "默认关闭"):
                        self.assertIn(word, features)

    def test_published_universal_links_remain_valid_with_platform_notice(self):
        for tag, name in LEGACY_INSTALLERS.items():
            release = website.Release(tag, self.sha)
            self.assertEqual(release.download, f"{REPOSITORY}/releases/download/{tag}/{name}")
            for lang in ROUTES:
                with self.subTest(tag=tag, lang=lang):
                    html = website.page(lang, release, website.mark_url())
                    self.assertIn(f'href="{release.download}.sha256"', html)
                    self.assertIn("Intel", html)
                    self.assertIn("Apple Silicon only" if lang == "en" else "仅支持 Apple Silicon", html)

    def test_new_releases_require_arm64_assets_and_advertise_apple_silicon_only(self):
        tag = "v0.1.3"
        name = "Seat-0.1.3-arm64.dmg"
        url = f"{REPOSITORY}/releases/download/{tag}/{name}"
        with mock.patch.object(website, "fetch", self.fetch):
            self.configure_release(tag, "Seat-0.1.3-universal.dmg")
            with self.assertRaisesRegex(ValueError, name):
                website.latest_release(tag)
            self.configure_release(tag, name)
            release = website.latest_release(tag)
        for lang in ROUTES:
            with self.subTest(lang=lang):
                html = website.page(lang, release, website.mark_url())
                self.assertEqual(html.count(f'href="{url}"'), 2)
                self.assertIn(f'href="{url}.sha256"', html)
                self.assertIn(f"shasum -a 256 -c {name}.sha256", html)
                self.assertIn("macOS 14+ · Apple Silicon", html)
                self.assertNotIn("Intel", html)
                self.assertNotIn("/releases/tag/v0.1.2", html)
                self.assertNotIn("universal", html.lower())

    def test_latest_release_requires_public_tag_and_matching_artifacts(self):
        with mock.patch.object(website, "fetch", self.fetch):
            self.assertEqual(website.latest_release(TAG), website.Release(TAG, self.sha))
            for bad in ({"tag_name": TAG + "-rc1"}, {"draft": True}, {"prerelease": True},
                        {"html_url": "https://example.invalid"}, {"assets": self.metadata["assets"][:1]},
                        {"assets": self.metadata["assets"] * 2}):
                with self.subTest(bad=bad), mock.patch.dict(self.metadata, bad), self.assertRaises(ValueError):
                    website.latest_release(TAG)
            for change in ({"browser_download_url": DMG + ".exe"}, {"state": "new"},
                           {"digest": "sha256:" + "a" * 64}, {"size": 0}):
                with self.subTest(change=change), mock.patch.dict(self.metadata["assets"][0], change), self.assertRaises(ValueError):
                    website.latest_release(TAG)
            self.dmg = b"X" + self.dmg[1:]
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                website.latest_release(TAG)

    def test_invalid_release_cannot_replace_verified_snapshot_or_pages(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(website, "fetch", self.fetch), \
                mock.patch("builtins.print"), \
                mock.patch.object(sys, "argv", [str(GENERATOR), "--update-release", TAG]), \
                mock.patch.object(website, "WEBSITE", Path(temp) / "website"), \
                mock.patch.object(website, "SNAPSHOT", Path(temp) / "release.json"):
            (website.WEBSITE / "assets").mkdir(parents=True)
            shutil.copy2(SITE / "assets/mark.png", website.WEBSITE / "assets")
            website.main()
            snapshot = website.SNAPSHOT.read_bytes()
            self.assertEqual(json.loads(snapshot), {"tag": TAG, "sha256": self.sha})
            pages = [website.WEBSITE / route.lstrip("/") / "index.html" for route in ROUTES.values()]
            originals = [page.read_bytes() for page in pages]
            self.assertTrue(all(self.sha.encode() in content for content in originals))
            self.metadata["draft"] = True
            with self.assertRaises(ValueError):
                website.main()
            self.assertEqual(website.SNAPSHOT.read_bytes(), snapshot)
            self.assertEqual([page.read_bytes() for page in pages], originals)

    def test_missing_mark_leaves_release_snapshot_and_pages_untouched(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(website, "fetch", self.fetch), \
                mock.patch.object(sys, "argv", [str(GENERATOR), "--update-release", TAG]), \
                mock.patch.object(website, "WEBSITE", Path(temp) / "website"), \
                mock.patch.object(website, "SNAPSHOT", Path(temp) / "release.json"):
            shutil.copytree(SITE, website.WEBSITE, ignore=shutil.ignore_patterns("assets"))
            shutil.copy2(SNAPSHOT, website.SNAPSHOT)
            paths = [website.SNAPSHOT, website.WEBSITE / "index.html", website.WEBSITE / "en/index.html"]
            before = [p.read_bytes() for p in paths]
            with self.assertRaisesRegex(FileNotFoundError, "mark.png"):
                website.main()
            self.assertEqual([p.read_bytes() for p in paths], before)

    def test_checksum_cannot_refer_to_the_wrong_installer(self):
        self.checksum = f"{self.sha}  other.dmg\n".encode()
        self.metadata["assets"][1].update(size=len(self.checksum), digest="sha256:" + hashlib.sha256(self.checksum).hexdigest())
        with mock.patch.object(website, "fetch", self.fetch), self.assertRaisesRegex(ValueError, "Published checksum"):
            website.latest_release(TAG)

    def test_live_verification_rejects_stale_html_or_asset(self):
        current = website.Release(TAG, DIGEST)
        responses = {PUBLIC_ORIGIN + route: (SITE / route.lstrip("/") / "index.html").read_bytes()
                     for route in ROUTES.values()}
        responses.update({PUBLIC_ORIGIN + "/assets/" + path.name: path.read_bytes() for path in (SITE / "assets").iterdir() if path.is_file()})
        for name in ["robots.txt", "sitemap.xml"]:
            responses[PUBLIC_ORIGIN + "/" + name] = (SITE / name).read_bytes()
        responses[PUBLIC_ORIGIN + website.mark_url()] = (SITE / "assets/mark.png").read_bytes()
        def redirect(args, text):
            self.assertTrue(args[-1].startswith("https://seatsix-mac.vercel.app/"))
            return "308 " + args[-1].replace("seatsix-mac", "seat-mac")

        with mock.patch.object(subprocess, "check_output", side_effect=redirect) as response, \
                mock.patch.object(website, "latest_release", return_value=current) as latest, \
                mock.patch.object(website, "fetch", responses.__getitem__):
            website.check_live(current)
            for path in ("/", "/en/", website.mark_url(), *website.ASSETS):
                with self.subTest(path=path), mock.patch.dict(responses, {PUBLIC_ORIGIN + path: b"stale"}), self.assertRaises(ValueError):
                    website.check_live(current)
            response.side_effect = None
            response.return_value = "308 " + PUBLIC_ORIGIN + "/"
            with self.assertRaisesRegex(ValueError, "Unexpected redirect"):
                website.check_live(current)
            latest.return_value = website.Release(TAG, self.sha)
            with self.assertRaises(ValueError):
                website.check_live(current)


if __name__ == "__main__":
    unittest.main()
