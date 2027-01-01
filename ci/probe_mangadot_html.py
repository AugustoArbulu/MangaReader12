"""Inspect one public catalogue, work and chapter on MangaDot without signing in."""

import re
import urllib.error
from html.parser import HTMLParser
from urllib.parse import urljoin, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

ORIGIN = "https://mangadot.net"
MAX_HTML = 4 * 1024 * 1024


def allowed(url):
    parts = urlsplit(url)
    return parts.scheme == "https" and parts.netloc.lower() == "mangadot.net"


class SameOriginRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not allowed(newurl):
            raise ValueError("Redirect outside the selected site")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class VisibleMarkup(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.work_links = set()
        self.chapter_links = set()
        self.chapter_images = []
        self.cover_images = 0
        self.image_types = set()

    def handle_starttag(self, tag, attributes):
        attrs = dict(attributes)
        if tag == "a" and attrs.get("href"):
            target = urljoin(ORIGIN, attrs["href"])
            if allowed(target):
                path = urlsplit(target).path
                if re.fullmatch(r"/manga/[0-9]+/?", path):
                    self.work_links.add(path)
                elif re.fullmatch(r"/chapter/[0-9]+/?", path):
                    self.chapter_links.add(path)
        if tag != "img":
            return
        src = attrs.get("src")
        if not src:
            return
        image = urljoin(ORIGIN, src)
        if not allowed(image):
            return
        if "reader-image" in (attrs.get("class") or "").split():
            self.chapter_images.append(image)
        elif "/cover" in urlsplit(image).path.lower() or ".webp" in urlsplit(image).path.lower():
            self.cover_images += 1
        extension = urlsplit(image).path.rsplit(".", 1)[-1].lower()
        if extension in ("jpg", "jpeg", "png", "webp", "avif", "gif", "svg"):
            self.image_types.add(extension)


def read(opener, url, accept, limit):
    with opener.open(Request(url, headers={"Accept": accept}), timeout=12) as response:
        if response.headers.get("cf-mitigated", "").lower() == "challenge":
            raise ValueError("The site returned a verification page")
        data = response.read(limit)
        return response.status, response.headers.get_content_type(), data


def main():
    opener = build_opener(SameOriginRedirect())
    pages = (
        ("catalogue", ORIGIN + "/"),
        ("work", ORIGIN + "/manga/24468"),
        ("chapter", ORIGIN + "/chapter/1101129?source=user"),
    )
    for label, url in pages:
        try:
            status, mime, body = read(opener, url, "text/html", MAX_HTML + 1)
            if mime != "text/html" or len(body) > MAX_HTML:
                print(f"MangaDot {label}: HTTP {status}, unsupported response ({mime}, {len(body)} bytes)")
                return
            parser = VisibleMarkup()
            parser.feed(body.decode("utf-8", errors="replace"))
            print(f"MangaDot {label}: HTTP {status}, work links={len(parser.work_links)}, "
                  f"chapter links={len(parser.chapter_links)}, reader images={len(parser.chapter_images)}, "
                  f"cover candidates={parser.cover_images}, image formats={','.join(sorted(parser.image_types))}")
            if label == "chapter" and parser.chapter_images:
                status, mime, prefix = read(opener, parser.chapter_images[0], "image/*", 16)
                print(f"MangaDot first public page: HTTP {status}, {mime}, "
                      f"WebP signature={prefix[:4] == b'RIFF' and prefix[8:12] == b'WEBP'}")
        except urllib.error.HTTPError as exc:
            challenge = exc.headers.get("cf-mitigated", "").lower() == "challenge"
            print(f"MangaDot {label}: HTTP {exc.code}, verification={challenge}")
            return
        except (OSError, ValueError) as exc:
            print(f"MangaDot {label}: {exc.__class__.__name__}")
            return


if __name__ == "__main__":
    main()
