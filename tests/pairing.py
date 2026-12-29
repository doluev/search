import os,tempfile,time,concurrent.futures
from unittest.mock import patch
with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"]=d+"/test.sqlite3"
    os.environ["MSX_API_TOKEN"]="admin-test"
    os.environ["BASE_URL"]="https://media.example.org"
    import server
    a=server.issue_user("a")
    b=server.issue_user("b")
    c=server.app.test_client()
    start=c.get("/msx/start.json")
    assert start.status_code==200 and start.json["parameter"]=="content:request:interaction:init@https://media.example.org/pair/plugin.html"
    assert c.get("/pair/plugin.html").status_code==200
    assert c.get("/home.json").status_code==401
    assert c.post("/pair/begin",data="x").status_code==403
    p=c.post("/pair/begin",json={}).json
    assert len(p["code"])==6 and p["code"].isdigit()
    secret=p["secret"]
    assert c.get("/home.json",query_string={"token":secret}).status_code==401
    assert c.post("/pair/status",json={"secret":secret}).json["state"]=="pending"
    assert c.post("/pair/status",json={"secret":"x"*43}).json["state"]=="expired"
    def approval(name):
        try:return server.approve_device(name,p["code"])
        except ValueError:return None
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        results=list(pool.map(approval,["a","a"]))
    ids=[x for x in results if x]
    assert len(ids)==1
    assert c.post("/pair/status",json={"secret":secret}).json["state"]=="approved"
    assert c.get("/home.json",headers={"Authorization":"Bearer "+secret}).status_code==200
    assert c.get("/status.json",query_string={"token":secret}).status_code==403
    with server.database() as db:
        row=db.execute("SELECT d.secret_hash,d.code,u.name FROM devices d JOIN users u ON u.id=d.owner_id WHERE d.id=?",(ids[0],)).fetchone()
        assert row==(server.token_hash(secret),None,"a")
    assert c.get("/favorites.json",query_string={"token":secret}).status_code==200
    p2=c.post("/pair/begin",json={}).json
    with server.database() as db:
        db.execute("UPDATE devices SET expires=? WHERE secret_hash=?",(time.time()-1,server.token_hash(p2["secret"])))
    assert c.post("/pair/status",json={"secret":p2["secret"]}).json["state"]=="expired"
    assert approval("a") is None
    try:server.approve_device("b",p2["code"]);assert False
    except ValueError:pass
    assert c.post("/pair/logout",json={"secret":secret}).status_code==200
    assert c.get("/home.json",query_string={"token":secret}).status_code==401
    p3=c.post("/pair/begin",json={}).json
    device_id=server.approve_device("a",p3["code"])
    runner=server.app.test_cli_runner()
    assert device_id in runner.invoke(args=["list-devices","a"]).output
    assert runner.invoke(args=["revoke-device",device_id]).exit_code==0
    assert c.get("/home.json",query_string={"token":p3["secret"]}).status_code==401
    p4=c.post("/pair/begin",json={}).json
    server.approve_device("a",p4["code"])
    server.revoke_user("a")
    server.issue_user("a")
    assert c.get("/home.json",query_string={"token":p4["secret"]}).status_code==401
    assert c.get("/home.json",query_string={"token":b}).status_code==200
    print("PAIRING, ONE-TIME APPROVAL, EXPIRY, HASHED SECRETS AND REVOCATION: PASS",flush=True)
