"""Check the subset of MSX content structure used by this application."""
import os
import tempfile
from urllib.parse import urlsplit, parse_qs

def check_content(payload):
    assert payload.get("type") in ("pages", "list")
    if "items" in payload:
        assert isinstance(payload.get("template"), dict), "Templated items require a template"
        assert isinstance(payload["template"].get("layout"), str)
        assert payload["items"]
        items = payload["items"]
    else:
        assert payload.get("pages")
        items = [item for page in payload["pages"] for item in page["items"]]
        assert items and all(item.get("layout") for item in items)
    for item in items:
        if "action" in item:
            prefix, url = item["action"].split(":", 1)
            assert prefix in ("video", "panel", "content")
            assert urlsplit(url).scheme in ("http", "https")
            assert urlsplit(url).netloc

with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"] = d + "/test.sqlite3"
    os.environ["MSX_API_TOKEN"] = "admin-test"
    import server
    token = server.issue_user("guest")
    client = server.app.test_client()
    assert client.get("/msx-test.json").status_code == 401
    page = client.get("/msx-test.json", query_string={"token": token})
    assert page.status_code == 200
    check_content(page.json)
    panel_url = urlsplit(page.json["items"][2]["action"].removeprefix("panel:"))
    assert parse_qs(panel_url.query)["token"] == [token]
    panel = client.get(panel_url.path + "?" + panel_url.query)
    assert panel.status_code == 200
    check_content(panel.json)
    with server.app.test_request_context():
        check_content(server.retry_panel(1, "Please wait").get_json())
    print("MSX CONTENT STRUCTURE, DEMO PAGE AND AUTHENTICATED PANEL: PASS")
