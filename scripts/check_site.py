"""Run after hugo --minify. Check only local build output, with no network access."""

import argparse
import json
import posixpath
import re
import sys
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import quote, unquote, urljoin, urlsplit


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.anchors = set()
        self.links = []

    def handle_starttag(self, tag, attrs):
        for key, value in attrs:
            if key == "id" or (tag == "a" and key == "name"):
                self.anchors.add(value)
            elif key == "src" or (key == "href" and value):
                self.links.append((self.getpos()[0], value or ""))
            elif key == "srcset" and value and "data:" not in value.lower():
                # Skip width/density descriptors and preserve commas inside URLs.
                for url in re.findall(r"(?:^|,)\s*(\S+?)(?=,\s|\s|$)", value):
                    self.links.append((self.getpos()[0], url))


def resolve(files, base, link):
    """Return a site-relative filename and fragment, or None for external links."""
    if not link.strip():
        raise ValueError("empty URL")
    url = urlsplit(urljoin(base, link.strip()))
    if url.scheme not in ("http", "https") or url.hostname != urlsplit(base).hostname:
        return None

    path = posixpath.normpath("/" + unquote(url.path).lstrip("/")).lstrip("/")
    if url.path.endswith("/") or path not in files:
        index = posixpath.join(path, "index.html")
        if index not in files:
            raise ValueError(f"missing target /{path}")
        path = index
    return path, unquote(url.fragment.split(":~:", 1)[0])


def check(root, base):
    files = {f.relative_to(root).as_posix() for f in root.rglob("*") if f.is_file()}
    pages = {}
    errors = []
    for required in ("index.html", "index.xml"):
        if required not in files:
            errors.append(f"missing {required}")

    for path in sorted(files):
        try:
            if path.endswith(".xml"):
                doc = ET.parse(root / path).getroot()
                items = doc.findall("channel/item") if doc.tag == "rss" else []
                if path == "index.xml" and not items:
                    raise ValueError("expected a nonempty homepage RSS feed")
                for i, item in enumerate(items, 1):
                    link = item.findtext("link", "")
                    target = resolve(files, urljoin(base, quote(path)), link)
                    if not target or not target[0].endswith(".html"):
                        raise ValueError(f"RSS item {i} must link to a local HTML page: {link!r}")
            elif path.endswith(".html"):
                page = Page()
                page.feed((root / path).read_text(encoding="utf-8"))
                page.close()
                pages[path] = page
        except (ET.ParseError, OSError, ValueError) as exc:
            errors.append(f"{path}: {exc}")

    # Check fragments only after every target page has been parsed.
    for source, page in pages.items():
        page_url = urljoin(base, quote(source))
        for line, link in page.links:
            try:
                target = resolve(files, page_url, link)
                if target is None:
                    continue
                path, fragment = target
                if path in pages and fragment and fragment.lower() != "top":
                    if fragment not in pages[path].anchors:
                        raise ValueError(f"missing anchor in {path}")
            except ValueError as exc:
                errors.append(f"{source}:{line}: {link!r}: {exc}")

    try:
        posts = json.loads((root / "index.json").read_text(encoding="utf-8"))
        if not isinstance(posts, list) or not posts:
            raise ValueError("expected a nonempty list of posts")
        for i, post in enumerate(posts):
            if not isinstance(post, dict) or not all(
                isinstance(post.get(key), str) and post[key].strip()
                for key in ("title", "permalink")
            ):
                raise ValueError(f"entry {i} needs a title and permalink")
            target = resolve(files, base, post["permalink"])
            if not target or target[0] not in pages:
                raise ValueError(f"entry {i} must link to a local HTML page")
    except (OSError, ValueError) as exc:
        errors.append(f"index.json: {exc}")

    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"Checked {len(pages)} HTML pages, {len(posts)} search entries and all XML files.")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, nargs="?", default=Path("public"))
    args = parser.parse_args()
    domain = (Path(__file__).resolve().parents[1] / "CNAME").read_text().strip()
    sys.exit(check(args.root, f"https://{domain}/"))
