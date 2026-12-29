import os,tempfile,socket
from unittest.mock import patch,Mock
with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"]=d+"/test.sqlite3"
    os.environ["MSX_API_TOKEN"]="admin-test"
    import server,bot
    default=server.get_domain()
    public=[(socket.AF_INET,socket.SOCK_STREAM,6,"",("93.184.216.34",443))]
    private=[(socket.AF_INET,socket.SOCK_STREAM,6,"",("127.0.0.1",443))]
    with patch("server.socket.getaddrinfo",return_value=public):
        assert "https://example.org" in bot.command("/setsource example.org/")
        assert server.get_domain()=="https://example.org"
        assert "https://example.org" in bot.command("/source")
        server.schema_ready.clear()
        assert server.get_domain()=="https://example.org"
        with patch("server.requests.get",return_value=Mock(text='<ul class="items with_spacer"></ul>')) as req:
            assert server.app.test_client().get("/input",query_string={"input":"test","token":"admin-test"}).status_code==200
            assert req.call_args.args[0]=="https://example.org/search"
        assert default in bot.command("/sourceback")
        assert server.get_domain()==default
        assert server.rollback_catalog_url()=="https://example.org"
    for invalid in ("http://example.org","https://127.0.0.1","https://localhost","https://x.internal","https://example.org/path","https://user@example.org","https://example.org:443","https://example.org?x=y"):
        try:server.set_catalog_url(invalid);assert False,invalid
        except ValueError:pass
    with patch("server.socket.getaddrinfo",return_value=private):
        try:server.set_catalog_url("other.example.org");assert False
        except ValueError:pass
    with patch("server.socket.getaddrinfo",side_effect=socket.gaierror()):
        try:server.set_catalog_url("other.example.org");assert False
        except ValueError:pass
    assert server.get_domain()=="https://example.org"
    print("CATALOG SETTINGS, LIVE RELOAD, ROLLBACK AND URL VALIDATION: PASS",flush=True)
