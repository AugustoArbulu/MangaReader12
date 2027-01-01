"""Check public metadata with normal HTTPS requests and no session credentials."""

import json
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, msg, headers, newurl):
        return None


def probe(label, url, headers):
    browser = urllib.request.build_opener(NoRedirect())
    try:
        with browser.open(urllib.request.Request(url, headers=headers), timeout=15) as response:
            content_type = response.headers.get_content_type()
            body = response.read(2_000_001)
            shape = ""
            if content_type == "application/json" and len(body) <= 2_000_000:
                payload = json.loads(body)
                shape = f" keys={list(payload)[:20]}" if isinstance(payload, dict) else f" rows={len(payload)}"
                if isinstance(payload, list) and payload and isinstance(payload[0], dict):
                    shape += f" row_keys={list(payload[0])[:24]}"
            return f"{label}: HTTP {response.status}, {content_type}, bytes={len(body)}{shape}"
    except urllib.error.HTTPError as error:
        challenge = error.headers.get("cf-mitigated", "").lower() == "challenge"
        content_type = error.headers.get_content_type()
        return f"{label}: HTTP {error.code}, {content_type}, verification={challenge}"
    except (OSError, ValueError) as error:
        return f"{label}: {type(error).__name__}"


def main():
    lanes = [
        ("MangaDot", [
            ("catalogue", "https://mangadot.net/api/search?" + urllib.parse.urlencode({
                "search": "Yotsuba", "page": 1, "adult": "false",
            }), {"Accept": "application/json"}),
            ("chapter metadata", "https://mangadot.net/api/manga/24468/chapters/list",
             {"Accept": "application/json"}),
        ]),
        ("Toonkotsu", [
            ("catalogue", "https://toonkotsu.com/browse?q=Yotsuba&_rsc=",
             {"Accept": "text/x-component", "RSC": "1"}),
            ("chapter metadata", "https://toonkotsu.com/api/chapters/wmdcnkp2d",
             {"Accept": "application/json"}),
        ]),
        ("Kagane", [
            ("catalogue", "https://kagane.moe/api/v2/series/trending?limit=3&is_pornographic=false",
             {"Accept": "application/json"}),
        ]),
    ]

    def check(lane):
        source, probes = lane
        results = []
        for label, url, headers in probes:
            result = probe(f"{source} {label}", url, headers)
            results.append(result)
            if any(f"HTTP {code}" in result for code in (401, 403, 429, 451)) or "verification=True" in result:
                break
        return results

    with ThreadPoolExecutor(max_workers=len(lanes)) as workers:
        for results in workers.map(check, lanes):
            for result in results:
                print(result)


if __name__ == "__main__":
    main()
