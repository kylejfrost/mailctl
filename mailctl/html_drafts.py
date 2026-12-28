"""Bounded, resource-free HTML drafting and MIME readback. Never renders HTML."""

from __future__ import annotations

import base64
import binascii
import json
import re
from collections.abc import Iterator
from email import policy
from email.message import EmailMessage
from email.parser import BytesParser
from html import escape
from html.parser import HTMLParser
from urllib.parse import urlsplit


MAX_HTML_BYTES = 512 * 1024
MAX_SOURCE_BYTES = 32 * 1024 * 1024  # Includes up to 18 MiB of attachments, encoded in MIME.
_TAGS = frozenset("a b blockquote body br caption center code dd div dl dt em h1 h2 h3 h4 h5 h6 hr html i img li ol p pre s small span strong sub sup table tbody td tfoot th thead tr u ul".split())
_VOID = frozenset({"br", "hr", "img"})
_GLOBAL = frozenset({"class", "dir", "id", "lang", "style", "title"})
_ATTRS = {
    "a": {"href"}, "img": {"src", "alt", "height", "width"},
    "table": {"align", "bgcolor", "border", "cellpadding", "cellspacing", "width", "role"},
    "td": {"align", "bgcolor", "colspan", "height", "rowspan", "valign", "width"},
    "th": {"align", "bgcolor", "colspan", "height", "rowspan", "scope", "valign", "width"},
    "p": {"align"}, "div": {"align"}, "ol": {"start", "type"},
}
_CSS = frozenset("""
    background-color border border-top border-right border-bottom border-left border-collapse
    border-radius border-width border-style border-color border-spacing border-left-style
    border-left-width border-left-color color display
    font font-family font-size font-style font-weight height letter-spacing line-height
    margin margin-top margin-right margin-bottom margin-left max-height max-width min-height
    min-width padding padding-top padding-right padding-bottom padding-left text-align
    text-decoration text-transform vertical-align white-space width word-spacing
""".split())
_CSS_VALUE = re.compile(r'''[\w .,%#'"!+-]+|rgba?\([0-9.,% ]+\)''', re.IGNORECASE | re.ASCII)
_DATA = re.compile(r"data:image/(png|jpeg|gif);base64,([A-Za-z0-9+/]+={0,2})", re.ASCII | re.IGNORECASE)
_MAGIC = {"png": (b"\x89PNG\r\n\x1a\n",), "jpeg": (b"\xff\xd8\xff",), "gif": (b"GIF87a", b"GIF89a")}


class InvalidHTML(ValueError):
    """The draft cannot safely use this HTML."""


def _style(value: str) -> str:
    declarations = []
    for declaration in value.split(";"):
        if not declaration.strip():
            continue
        name, _, prop = declaration.partition(":")
        name, prop = name.strip().lower(), prop.strip()
        if name not in _CSS or not _CSS_VALUE.fullmatch(prop):
            raise InvalidHTML("Use only supported, resource-free inline CSS in draft HTML.")
        declarations.append(f"{name}: {prop}")
    return "; ".join(declarations)


def _image(value: str) -> None:
    match = _DATA.fullmatch(value)
    if not match:
        raise InvalidHTML("HTML images must use Base64 PNG, JPEG or GIF data URIs; no remote or local URLs.")
    mime, encoded = match.groups()
    try:
        raw = base64.b64decode(encoded, validate=True)
    except (ValueError, binascii.Error):
        raise InvalidHTML("The inline image has invalid Base64.") from None
    if not raw.startswith(_MAGIC[mime.lower()]):
        raise InvalidHTML("The inline image does not match its declared image format.")


def _href(value: str) -> None:
    try:
        url = urlsplit(value)
    except ValueError:
        raise InvalidHTML("Invalid draft HTML link.") from None
    if (any(ord(char) <= 32 or ord(char) == 127 or char == "\\" for char in value)
            or not ((url.scheme in {"http", "https"} and url.hostname)
                    or (url.scheme == "mailto" and url.path))):
        raise InvalidHTML("Draft HTML links must be absolute HTTP, HTTPS or mailto URLs.")


class _SafeHTML(HTMLParser):
    def __init__(self, fragment: bool, readback: bool) -> None:
        super().__init__(convert_charrefs=True)
        self.fragment = fragment
        self.readback = readback
        self.parts: list[str] = []
        self.images: list[str] = []
        self.stack: list[str] = []
        self.visible = False
        self.head_seen = False
        self.wrapper_depth: int | None = None
        self.quote_depth: int | None = None
        self.quoted = False

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        # Ignore only inert document metadata, never a stylesheet, base URL,
        # refresh directive or other active content hidden in a head.
        if tag == "head" and self.stack == ["html"] and not self.head_seen and not self.visible and not attrs:
            self.head_seen = True
            self.stack.append("head")
            return
        if "head" in self.stack:
            if self.stack[-1] == "head" and tag == "title" and not attrs:
                self.stack.append("title")
                return
            props = {key: (value or "").strip().lower() for key, value in attrs}
            if self.stack[-1] == "head" and tag == "meta" and len(props) == len(attrs):
                if props == {"charset": "utf-8"} or (
                    props.keys() == {"http-equiv", "content"} and props["http-equiv"] == "content-type"
                    and re.fullmatch(r"text/html;\s*charset\s*=\s*utf-8", props["content"])
                ):
                    return
            raise InvalidHTML("Only title and UTF-8 charset metadata are supported in a draft HTML head.")
        if self.readback:
            # Native Mail wraps the scripted body in this quote (builder note
            # D7). Ignore only that outer pair and report its presence.
            depth = len(self.stack)
            if (tag == "div" and attrs == [("class", "Apple-Mail-URLShareWrapperClass")]
                    and not self.quoted and self.stack in ([], ["body"], ["html"], ["html", "body"])
                    and not "".join(self.parts).strip()):
                self.wrapper_depth = depth
                self.stack.append(tag)
                return
            if tag == "blockquote" and self.wrapper_depth == depth - 1 and not self.quoted:
                props = dict(attrs)
                if len(props) == len(attrs) and props.keys() <= {"type", "style"} and props.get("type") == "cite":
                    _style(props.get("style") or "")
                    self.quoted = True
                    self.quote_depth = depth
                    self.stack.append(tag)
                    return
        if tag not in _TAGS:
            raise InvalidHTML("The draft contains an unsupported HTML element.")
        seen = set()
        items = []
        for key, value in attrs:
            if key in seen or value is None or key not in _GLOBAL | _ATTRS.get(tag, set()):
                raise InvalidHTML("The draft contains an unsupported or repeated HTML attribute.")
            seen.add(key)
            if key == "src":
                _image(value)
                self.images.append(value)
            elif key == "href":
                _href(value)
            elif key == "style":
                value = _style(value)
            items.append(f' {key}="{escape(value, quote=True)}"')
        if tag == "img":
            if "src" not in seen:
                raise InvalidHTML("A draft image needs an inline data URI.")
            self.visible = True
        if (tag == "html" and self.stack) or (tag == "body" and self.stack not in ([], ["html"])):
            raise InvalidHTML("HTML document wrappers cannot be nested inside draft content.")
        if self.fragment and tag in {"html", "body"}:
            if attrs:
                raise InvalidHTML("Put body styling on an inner element instead of the HTML document wrapper.")
            self.stack.append(tag)
            return
        self.parts.append(f"<{tag}{''.join(sorted(items))}>")
        if tag not in _VOID:
            self.stack.append(tag)
            if len(self.stack) > 64:
                raise InvalidHTML("Draft HTML is nested too deeply.")

    def handle_endtag(self, tag: str) -> None:
        if not self.stack or self.stack.pop() != tag:
            raise InvalidHTML("Draft HTML tags must be explicitly and correctly closed.")
        if tag == "blockquote" and self.quote_depth == len(self.stack):
            self.quote_depth = None
            return
        if tag == "div" and self.wrapper_depth == len(self.stack):
            if not self.quoted:
                raise InvalidHTML("Mail's expected quote wrapper is missing its quotation.")
            self.wrapper_depth = None
            return
        if tag not in {"head", "title"} and (not self.fragment or tag not in {"html", "body"}):
            self.parts.append(f"</{tag}>")

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag not in _VOID and tag != "meta":
            raise InvalidHTML("Use an explicit closing tag in draft HTML.")
        self.handle_starttag(tag, attrs)

    def handle_data(self, data: str) -> None:
        if "head" in self.stack:
            if self.stack[-1] != "title" and data.strip():
                raise InvalidHTML("Draft text must be in the HTML body, not the head.")
            return
        self.visible |= bool(data.strip())
        self.parts.append(escape(data, quote=False))

    def handle_decl(self, decl: str) -> None:
        if decl.casefold() != "doctype html":
            raise InvalidHTML("Only the HTML doctype is supported for drafts.")

    def unknown_decl(self, data: str) -> None:
        raise InvalidHTML("Unsupported draft HTML declaration.")

    def handle_pi(self, data: str) -> None:
        raise InvalidHTML("Processing instructions are not supported in draft HTML.")


def _canonical(text: str, *, fragment: bool, readback: bool = False) -> tuple[str, bool, list[str]]:
    try:
        # Leave room for Mail's outer document and quote metadata on readback.
        if len(text.encode("utf-8")) > MAX_HTML_BYTES + (16 * 1024 if readback else 0):
            raise InvalidHTML("Draft HTML is too large (512 KiB UTF-8 maximum).")
        if "\0" in text:
            raise InvalidHTML("Draft HTML cannot contain a NUL character.")
        parser = _SafeHTML(fragment, readback)
        parser.feed(text.replace("\r\n", "\n").replace("\r", "\n"))
        parser.close()
    except (UnicodeError, AssertionError) as exc:
        raise InvalidHTML("Draft HTML is not valid UTF-8 markup.") from exc
    if parser.stack:
        raise InvalidHTML("Draft HTML is missing a closing tag.")
    if not parser.visible:
        raise InvalidHTML("Draft HTML must contain text or an inline image.")
    result = "".join(parser.parts).strip()
    if len(result.encode("utf-8")) > MAX_HTML_BYTES:
        raise InvalidHTML("Draft HTML is too large after escaping (512 KiB UTF-8 maximum).")
    return result, parser.quoted, parser.images


def clean_html(text: str, *, fragment: bool = False) -> str:
    """Re-serialize allowlisted markup so no ambiguous input reaches Mail's HTML parser."""
    return _canonical(text, fragment=fragment)[0]


def plain_html(text: str) -> str:
    return "<br>\n".join(escape(line, quote=False) for line in text.splitlines())


def compose_html(body: str | None, signature: str | None, original: str = "") -> str:
    """Inputs are a validated body/signature fragment and an untrusted plain-text quote."""
    parts = [body or ""]
    if signature:
        parts.append(f"<div>{signature}</div>")
    if original:
        parts.append(f"<blockquote>{plain_html(original.rstrip())}</blockquote>")
    # Mail supplies the saved document's outer HTML/Body and quote wrapper.
    return clean_html("\n".join(parts), fragment=True)


def _body_html(msg: EmailMessage) -> Iterator[EmailMessage]:
    """Visit body alternatives, never HTML attached as a file or forwarded message."""
    if msg.defects or msg.get_content_disposition() == "attachment" or msg.get_filename():
        return
    if any(len(msg.get_all(header, [])) > 1 for header in ("Content-Type", "Content-Transfer-Encoding", "Content-Disposition")):
        return
    kind = msg.get_content_type()
    if kind == "text/html" and not msg.is_multipart():
        yield msg
    elif kind == "multipart/alternative":
        for part in msg.iter_parts():
            yield from _body_html(part)
    elif kind in {"multipart/mixed", "multipart/related"} and msg.is_multipart():
        start = msg.get_param("start") if kind == "multipart/related" else None
        children = list(msg.iter_parts())
        if kind == "multipart/mixed":
            # Mail's body must be first. Ignore only explicitly attached files;
            # a second inline part can change what the recipient actually sees.
            for sibling in children[1:]:
                dispositions = sibling.get_all("Content-Disposition", [])
                if (sibling.defects or len(dispositions) != 1 or dispositions[0].defects
                        or sibling.get_content_disposition() != "attachment"):
                    raise InvalidHTML("The saved draft has an additional inline MIME body part.")
        if start is not None:
            children = [part for part in children if part["Content-ID"] == start]
            if len(children) != 1:
                return
        if children:
            yield from _body_html(children[0])


def _mime_match(source: str, expected: str) -> bool | None:
    """Return whether Mail wrapped the matching body, or None if not verified."""
    try:
        raw = source.encode("utf-8")
        if not raw or len(raw) > MAX_SOURCE_BYTES:
            return None
        parts = list(_body_html(BytesParser(policy=policy.default).parsebytes(raw)))
        if len(parts) != 1:
            return None
        part = parts[0]
        encoding = str(part.get("Content-Transfer-Encoding", "7bit")).strip().lower()
        if encoding not in {"7bit", "8bit", "binary", "base64", "quoted-printable"}:
            return None
        html = part.get_content(errors="strict")
        if not part.defects:
            actual, quoted, _ = _canonical(html, fragment=True, readback=True)
            if actual == clean_html(expected, fragment=True):
                return quoted
    except (LookupError, ValueError, TypeError, RecursionError):
        pass
    return None


def verify_mime(source: str, expected: str) -> bool:
    """Prove the decoded HTML body, not a header, window or attachment, matches the request."""
    return _mime_match(source, expected) is not None


def worker(data: bytes) -> int:
    """Private framed IPC from the sealed native host, not a hosted or CLI verb."""
    try:
        request = json.loads(data)
        if "source" in request:
            match = _mime_match(request["source"], request["html"])
            print(json.dumps({"verified": match is not None, **({"quoted": True} if match else {})}))
        else:
            html, _, images = _canonical(request["html"], fragment=True)
            print(json.dumps({"html": html, "images": images}))
    except InvalidHTML as exc:
        print(json.dumps({"invalid": str(exc)}))
    except (ValueError, TypeError, KeyError, AttributeError):
        return 1
    return 0
