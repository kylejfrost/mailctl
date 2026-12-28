import base64
import json
from email.message import EmailMessage
from email import policy

import pytest

from mailctl.cli import build_parser
from mailctl import broker
from mailctl.mcp.catalog import TOOLS
from mailctl.mcp import executor as executor_module
from mailctl.mcp.executor import Executor

from .test_drafts import ICLOUD, call, host  # noqa: F401 (pytest fixture)


def test_new_html_uses_distinct_native_verb(host):
    code, _ = call("draft-create", to=["person@example.test"], subject="HTML", html_body="<p>Hello <strong>world</strong></p>")
    assert code == 0
    event, = host["events"]
    assert event["verb"] == "html-draft-create"
    assert "<strong>world</strong>" in event["draft"]["htmlContent"]
    assert not event["draft"].get("body")


@pytest.mark.parametrize("verb", ["draft-create", "reply-draft", "forward-draft"])
def test_cli_and_mcp_expose_explicit_html(verb):
    name = "mailctl_" + verb.replace("-", "_")
    spec = next(spec for spec in TOOLS if spec.name == name)
    arguments = {"id": "11", "html_body": "<p>Hello</p>", "html_signature": "<b>Ada</b>"}
    parsed = build_parser().parse_args(spec.argv(arguments))
    assert parsed.html_body == arguments["html_body"]
    assert parsed.html_signature == arguments["html_signature"]
    assert {"html_body", "html_signature"} <= set(spec.input_schema["properties"])


def test_reply_keeps_source_identity_and_escapes_quote(host):
    host["body"]["11"] = '<img src="file:///should-not-load"> & literal'
    code, _ = call("reply-draft", id="11", account="iCloud", all=True, html_body="<b>Reply</b>",
                   html_signature="<em>Ada</em>")
    assert code == 0
    event, = host["events"]
    assert event["verb"] == "html-reply-draft"
    assert event["targets"][0]["accountId"] == ICLOUD
    assert event["draft"]["replyAll"] is True
    assert "alias@me.example" in event["draft"]["exclude"]
    html = event["draft"]["htmlContent"]
    assert "<b>Reply</b>" in html
    assert html.index("<em>Ada</em>") < html.index("&lt;img")
    assert "&amp; literal" in html


def test_html_forward_stages_downloaded_source_attachments(host):
    host["attachments"]["11"] = [{"partId": "2", "name": "fixture.txt", "bytes": b"fixture"}]
    code, _ = call("forward-draft", id="11", to=["person@example.test"], html_body="<b>See below</b>")
    assert code == 0
    event, = host["events"]
    assert event["verb"] == "html-forward-draft"
    assert event["_filesExist"] == [True]
    assert "Begin forwarded message" in event["draft"]["htmlContent"]


def test_file_signature_preserves_plain_body_and_accepts_inline_logo(host, tmp_path):
    # Known 1x1 PNG test fixture.
    png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNgAAAAAgABSK+kcQAAAABJRU5ErkJggg=="
    assert base64.b64decode(png).startswith(b"\x89PNG")
    path = tmp_path / "sig.html"
    path.write_text(f'<table><tr><td><img src="data:image/png;base64,{png}" alt="Logo" width="20"></td></tr></table>')
    code, _ = call("draft-create", to=["person@example.test"], subject="HTML", body="Test <literal> & text",
                   html_signature_file=str(path))
    assert code == 0
    event, = host["events"]
    assert "Test &lt;literal&gt; &amp; text" in event["draft"]["htmlContent"]
    assert f"data:image/png;base64,{png}" in event["draft"]["htmlContent"]


@pytest.mark.parametrize("options", [
    {"html_body": "<p>x</p>", "body": "text"},
    {"html_body": "<p>x</p>", "html_body_file": "must-not-read"},
    {"html_body": "<p>x</p>", "open": True},
    {"html_body": "<p>x</p>", "signature": "Office"},
    {"html_body": "<p>x</p>", "template": "must-not-read"},
    {"html_body": ""},
    {"html_signature": "<b>x</b>", "html_signature_file": "must-not-read"},
])
def test_conflicting_or_empty_html_fails_before_native_call(host, options):
    code, report = call("draft-create", to=["person@example.test"], subject="HTML", **options)
    assert code != 0
    assert report["code"] in {"invalid_argument", "invalid_html"}
    assert not host["events"]


@pytest.mark.parametrize("bad_html", [
    '<img src="file:///must-not-read">',
    '<img src="https://example.test/logo.png">',
    '<img src="data:image/svg+xml;base64,PHN2Zy8+">',
    '<img src="data:image/png;base64,PGh0bWw+">',
    '<img srcset="https://example.test/logo.png" src="https://example.test/logo2.png">',
    '<a href="java&#x09;script:alert(1)">No</a>',
    '<div style="background-color: url(file:///must-not-read)">No</div>',
    '<style>@import "https://example.test/style.css"</style><p>No</p>',
    '<script>No</script>',
    '<div onclick="alert(1)">No</div>',
])
def test_rejects_active_or_external_html(host, bad_html):
    code, report = call("draft-create", to=["person@example.test"], subject="HTML", html_body=bad_html)
    assert code != 0
    assert report["code"] == "invalid_html"
    assert not host["events"]


def test_saved_html_is_not_claimed_if_host_omits_verification(host):
    code, report = call("draft-create", to=["person@example.test"], subject="New", html_body="<b>Hello</b>",
                        request_id="safe-html")
    assert code == 0
    assert report["created"] is True
    assert report["verified"] is report["htmlVerified"] is False
    assert report["status"] == "partial"
    _, replay = call("draft-create", to=["person@example.test"], subject="New", html_body="<b>Hello</b>",
                     request_id="safe-html")
    assert replay["replayed"] is True and replay["htmlVerified"] is False
    assert len(host["events"]) == 1


def test_sealed_worker_lists_only_canonical_image_sources(capsys):
    from mailctl.html_drafts import worker

    uri = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNgAAAAAgABSK+kcQAAAABJRU5ErkJggg=="
    html = f'<p>{uri}</p><img alt="Logo" src="{uri}">'
    assert worker(json.dumps({"html": html}).encode()) == 0
    assert json.loads(capsys.readouterr().out) == {"html": html, "images": [uri]}


def test_mime_readback_requires_exact_decoded_primary_html():
    from mailctl.html_drafts import verify_mime

    expected = '<html><body><p style="color: red">Résumé</p></body></html>'
    msg = EmailMessage(policy=policy.SMTP)
    msg.set_content("Résumé")
    msg.add_alternative(expected, subtype="html", cte="quoted-printable")
    msg.add_attachment(b"fixture", maintype="application", subtype="octet-stream", filename="fixture.txt")
    assert verify_mime(msg.as_string(), expected)
    assert not verify_mime(msg.as_string(), expected.replace("red", "blue"))


@pytest.mark.parametrize("subtype", ["plain", "html"])
@pytest.mark.parametrize("disposition", [None, "inline"])
def test_mime_readback_rejects_extra_mixed_body_sibling(subtype, disposition):
    from mailctl.html_drafts import verify_mime

    expected = "<p>Requested body</p>"
    msg = EmailMessage(policy=policy.SMTP)
    msg.set_content(expected, subtype="html")
    msg.add_attachment(b"fixture", maintype="application", subtype="octet-stream", filename="fixture.txt")
    assert verify_mime(msg.as_string(), expected)

    extra = EmailMessage()
    extra.set_content("Extra body", subtype=subtype, disposition=disposition,
                      filename="still-inline.txt" if disposition == "inline" else None)
    msg.attach(extra)
    assert not verify_mime(msg.as_string(), expected)


def test_html_attachment_and_literal_markup_do_not_verify_as_body():
    from mailctl.html_drafts import verify_mime

    expected = "<html><body><p>Test</p></body></html>"
    msg = EmailMessage(policy=policy.SMTP)
    msg.set_content(expected)
    msg.add_attachment(expected, subtype="html", filename="false-positive.html")
    nested = EmailMessage()
    nested.set_content(expected, subtype="html")
    msg.add_attachment(nested)
    assert not verify_mime(msg.as_string(), expected)


def test_mime_readback_accepts_inert_document_wrapping_but_not_altered_link_or_style():
    from mailctl.html_drafts import verify_mime

    expected = '<html><body><a style="color: red" href="https://example.test/">Résumé</a></body></html>'
    actual = ('<!doctype html><html><head><meta http-equiv="Content-Type" '
              'content="text/html; charset=UTF-8"></head><body>\n'
              '<a href="https://example.test/" style="color:red;">Résumé</a>\n</body></html>')
    msg = EmailMessage(policy=policy.SMTP)
    msg.set_content(actual, subtype="html", cte="base64")
    assert verify_mime(msg.as_string(), expected)
    assert not verify_mime(msg.as_string(), expected.replace("example.test", "different.test"))
    assert not verify_mime(msg.as_string(), expected.replace("red", "blue"))


def test_mime_readback_recognizes_mail_quote_wrapper_but_not_loss_or_added_content(capsys):
    from mailctl.html_drafts import verify_mime, worker

    expected = '<p><b>Hello</b></p><div><em>Ada</em></div>'
    stored = ('<html><body><div class="Apple-Mail-URLShareWrapperClass">'
              '<blockquote type="cite" style="border-left-style: none; padding-left: 0px;">'
              + expected + '</blockquote></div></body></html>')
    msg = EmailMessage(policy=policy.SMTP)
    msg.set_content(stored, subtype="html", cte="quoted-printable")
    assert worker(json.dumps({"html": expected, "source": msg.as_string()}).encode()) == 0
    assert json.loads(capsys.readouterr().out) == {"verified": True, "quoted": True}
    msg.set_content(stored.replace("<b>Hello</b>", "Hello"), subtype="html")
    assert not verify_mime(msg.as_string(), expected)
    msg.set_content(stored.replace("</blockquote>", "<p>Extra words</p></blockquote>"), subtype="html")
    assert not verify_mime(msg.as_string(), expected)


def test_new_html_requires_subject_without_touching_host(host):
    code, report = call("draft-create", to=["person@example.test"], html_body="<p>Hello</p>")
    assert code != 0
    assert "subject" in report["message"]
    assert not host["events"]


def test_legacy_host_refuses_html_and_releases_request_id(host):
    host["raise"] = broker.HostedBrokerError(
        "invalid_argument", "MailCTL does not send Apple Mail the verb html-draft-create."
    )
    options = {"to": ["person@example.test"], "subject": "HTML", "html_body": "<b>Hello</b>", "request_id": "html-upgrade"}
    code, report = call("draft-create", **options)
    assert code != 0
    assert "newer Capability Host" in report["message"]
    host["raise"] = None
    host["reply"] = {"created": True, "status": "ok", "verified": True, "htmlVerified": True}
    assert call("draft-create", **options)[0] == 0
    assert [event["verb"] for event in host["events"]] == ["html-draft-create", "html-draft-create"]


def test_html_body_file_accepts_document_wrapper(host, tmp_path):
    path = tmp_path / "body.html"
    path.write_text('<!DOCTYPE html><html><body><p>Résumé</p></body></html>', encoding="utf-8-sig")
    code, _ = call("draft-create", to=["person@example.test"], subject="HTML", html_body_file=str(path))
    assert code == 0
    event, = host["events"]
    assert event["draft"]["htmlContent"] == "<p>Résumé</p>"


def test_html_request_id_binds_format_and_signature(host):
    opts = {"to": ["person@example.test"], "subject": "HTML", "request_id": "unique-rich-draft"}
    assert call("draft-create", **opts, html_body="<p>Hello</p>", html_signature="<b>Ada</b>")[0] == 0
    assert call("draft-create", **opts, html_body="<p>Hello</p>", html_signature="<b>Ben</b>")[0] != 0
    assert call("draft-create", **opts, body="Hello")[0] != 0
    assert len(host["events"]) == 1


def test_isolated_mcp_does_not_put_large_html_on_command_line(monkeypatch):
    html = "<p>" + "x" * 120_000 + "</p>"
    calls = []
    run = executor_module.subprocess.run

    def record(argv, **kwargs):
        calls.append(argv)
        return run(argv, **kwargs)

    monkeypatch.setattr(executor_module.subprocess, "run", record)
    executor = Executor(isolate=True)
    try:
        code, out, err = executor._invoke(["draft-create", "--to=invalid", "--subject=HTML", f"--html-body={html}"])
    finally:
        executor.close()
    assert code != 0
    assert json.loads(out or err)["code"] == "invalid_address"
    assert len(calls) == 1 and all(html not in arg for arg in calls[0])