import os,tempfile,time
from unittest.mock import patch,Mock
with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"]=d+"/test.sqlite3"
    os.environ["MSX_API_TOKEN"]="admin-test"
    import server, bot
    admin=12345678
    assert bot.admin_ids("12345678, 999")=={admin,999}
    assert not bot.admin_ids("12345678,bad")
    def update(text, uid=admin, kind="private", age=0):
        return {"message":{"from":{"id":uid},"chat":{"id":uid,"type":kind},"date":time.time()-age,"text":text}}
    def send(text):
        result=bot.handle_update(update(text),{admin})
        assert result[0]==admin
        return result[1]
    assert bot.handle_update(update("/add Eve",uid=99),{admin}) is None
    assert bot.handle_update(update("/add Eve",kind="group"),{admin}) is None
    assert bot.handle_update(update("/add Eve",age=400),{admin}) is None
    assert "создан" in send("/add Alex")
    assert "существует" in send("/add Alex")
    assert "Alex" in send("/users") and "Eve" not in send("/users")
    c=server.app.test_client()
    p=c.post("/pair/begin",json={}).json
    assert "подключён" in send("/pair Alex "+p["code"])
    assert "просрочен" in send("/pair Alex "+p["code"])
    assert c.get("/home.json",query_string={"token":p["secret"]}).status_code==200
    did=send("/devices Alex").split()[0]
    assert "отключено" in send("/unpair "+did)
    assert c.get("/home.json",query_string={"token":p["secret"]}).status_code==401
    p=c.post("/pair/begin",json={}).json
    assert "подключён" in send("/pair Alex "+p["code"])
    assert "отключены" in send("/block Alex")
    assert c.get("/home.json",query_string={"token":p["secret"]}).status_code==401
    assert "восстановлен" in send("/unblock Alex")
    assert c.get("/home.json",query_string={"token":p["secret"]}).status_code==401
    with patch("bot.requests.get",return_value=Mock(status_code=200)):
        assert "работает" in send("/status")
    with patch("bot.requests.Session") as session:
        session.return_value.post.return_value.json.return_value={"ok":True,"result":[]}
        api=bot.Telegram("test-token")
        assert api.call("getUpdates",{"timeout":25})==[]
        api.reply(admin,"ok")
        assert session.return_value.post.call_args.kwargs["json"]=={"chat_id":admin,"text":"ok"}
    print("TELEGRAM ADMIN ALLOWLIST, PAIRING, REVOCATION, STATUS AND MOCK API: PASS",flush=True)
