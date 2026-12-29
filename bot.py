"""Private Telegram administration via long polling; no inbound ports."""
import os
import re
import secrets
import sqlite3
import time
import uuid
import logging
from pathlib import Path
from datetime import datetime, timezone
import requests
import server

log = logging.getLogger("telegram-admin")
HELP = """Media Center — управление
/add ИМЯ — создать пользователя
/pair ИМЯ 123456 — подтвердить код телевизора
/users — список пользователей
/devices ИМЯ — список устройств
/unpair ID — отключить устройство
/block ИМЯ — отключить аккаунт и все устройства
/unblock ИМЯ — вернуть доступ (нужна новая привязка)
/source — текущий адрес каталога
/setsource ДОМЕН — изменить адрес каталога
/sourceback — вернуть предыдущий адрес
/status — состояние MSX и базы
/help — команды"""

def admin_ids(raw):
    parts = raw.split(",")
    if not raw or any(not re.fullmatch(r"[1-9][0-9]{0,15}", x.strip()) for x in parts):
        return set()
    return {int(x.strip()) for x in parts}

def valid_name(name):
    name = name.strip()
    if not name or len(name)>80 or any(ord(c)<32 for c in name):
        raise ValueError("Укажите имя пользователя (до 80 символов).")
    return name

def create_user(name):
    name = valid_name(name)
    with server.database() as db:
        inserted = db.execute("INSERT INTO users(id,name,token_hash,enabled) VALUES(?,?,?,1) ON CONFLICT(name) DO NOTHING",(uuid.uuid4().hex,name,server.token_hash(secrets.token_urlsafe(32)))).rowcount
    return bool(inserted)

def enable_user(name):
    name = valid_name(name)
    with server.database() as db:
        return bool(db.execute("UPDATE users SET enabled=1,token_hash=? WHERE name=? AND enabled=0",(server.token_hash(secrets.token_urlsafe(32)),name)).rowcount)

def command(text):
    cmd, _, arg = text.strip().partition(" ")
    cmd = cmd.split("@",1)[0].lower()
    arg = arg.strip()
    if cmd in ("/start","/help"):
        return HELP
    if cmd=="/add":
        return "Пользователь создан. Теперь подтвердите код телевизора." if create_user(arg) else "Пользователь уже существует; доступ не изменён."
    if cmd=="/pair":
        name, sep, code = arg.rpartition(" ")
        if not sep or not re.fullmatch(r"[0-9]{6}",code):
            return "Формат: /pair ИМЯ 123456"
        try:
            server.approve_device(valid_name(name),code)
        except ValueError as exc:
            return {"Active user not found":"Активный пользователь не найден.","Device limit reached":"Достигнут лимит устройств.","Code expired or already used":"Код просрочен или уже использован."}.get(str(exc),"Не удалось подтвердить код.")
        return "Телевизор подключён. Нажмите «Проверить подключение» на экране."
    if cmd=="/users":
        with server.database() as db:
            rows=db.execute("SELECT u.name,u.enabled,(SELECT COUNT(*) FROM devices d WHERE d.owner_id=u.id AND d.approved IS NOT NULL AND d.expires>?) FROM users u ORDER BY u.name LIMIT 100",(time.time(),)).fetchall()
        return "\n".join(f"{'🟢' if enabled else '🔴'} {name} — устройств: {n}" for name,enabled,n in rows) or "Нет пользователей."
    if cmd=="/devices":
        with server.database() as db:
            rows=db.execute("SELECT d.id,d.expires FROM devices d JOIN users u ON u.id=d.owner_id WHERE u.name=? AND d.approved IS NOT NULL AND d.expires>? ORDER BY d.approved DESC",(valid_name(arg),time.time())).fetchall()
        return "\n".join(f"{did} — до {datetime.fromtimestamp(expiry,timezone.utc):%Y-%m-%d} UTC" for did,expiry in rows) or "Нет активных устройств."
    if cmd=="/unpair":
        if not re.fullmatch(r"[0-9a-f]{32}",arg):
            return "Формат: /unpair ID (см. /devices ИМЯ)"
        with server.database() as db:
            n=db.execute("DELETE FROM devices WHERE id=? AND approved IS NOT NULL",(arg,)).rowcount
        return "Устройство отключено." if n else "Устройство не найдено."
    if cmd=="/block":
        return "Аккаунт и все устройства отключены." if server.revoke_user(valid_name(arg)) else "Пользователь не найден."
    if cmd=="/unblock":
        return "Аккаунт восстановлен. Требуется новая привязка телевизора." if enable_user(arg) else "Пользователь не найден или уже активен."
    if cmd=="/source":
        return "Текущий адрес каталога: " + server.get_domain()
    if cmd=="/setsource":
        return "Адрес сохранён: " + server.set_catalog_url(arg) + "\nНовые поиски используют этот адрес. DNS проверен; работу каталога проверьте поиском."
    if cmd=="/sourceback":
        return "Предыдущий адрес восстановлен: " + server.rollback_catalog_url()
    if cmd=="/status":
        try:
            healthy=requests.get(os.environ.get("MSX_HEALTH_URL","http://msx:5000/health"),timeout=5).status_code==200
        except requests.RequestException:
            healthy=False
        with server.database() as db:
            users=db.execute("SELECT COUNT(*) FROM users WHERE enabled=1").fetchone()[0]
            devices=db.execute("SELECT COUNT(*) FROM devices WHERE approved IS NOT NULL AND expires>?",(time.time(),)).fetchone()[0]
            pending=db.execute("SELECT COUNT(*) FROM devices WHERE approved IS NULL AND expires>?",(time.time(),)).fetchone()[0]
        return f"MSX: {'работает' if healthy else 'недоступен'}\nАктивных пользователей: {users}\nУстройств: {devices}\nОжидают привязки: {pending}\nКаталог: {server.get_domain()}"
    return HELP

def handle_update(update, admins):
    msg=update.get("message") or {}
    chat=msg.get("chat") or {}
    sender=msg.get("from") or {}
    uid=sender.get("id")
    if type(uid) is not int or uid not in admins or chat.get("type")!="private" or chat.get("id")!=uid:
        return None
    if msg.get("date",0)<time.time()-300:
        return None
    text=msg.get("text")
    if not isinstance(text,str) or not text.startswith("/") or len(text)>512:
        return None
    try:
        reply=command(text)
    except ValueError as exc:
        reply=str(exc)
    except (sqlite3.Error,requests.RequestException):
        log.warning("Admin command failed")
        reply="Временная ошибка. Повторите команду."
    return uid,reply

class Telegram:
    def __init__(self, token):
        self.base="https://api.telegram.org/bot"+token+"/"
        self.session=requests.Session()
    def call(self, method, data, timeout=15):
        r=self.session.post(self.base+method,json=data,timeout=(5,timeout))
        body=r.json()
        if not body.get("ok"):
            # Never log response bodies or request URLs: they may expose credentials.
            raise RuntimeError("Telegram API rejected request")
        return body["result"]
    def reply(self, chat, text):
        for i in range(0,len(text),3500):
            self.call("sendMessage",{"chat_id":chat,"text":text[i:i+3500]})

HEARTBEAT = Path("/tmp/msx-bot-heartbeat")

def heartbeat():
    HEARTBEAT.touch()

def main():
    heartbeat()
    token=os.environ.get("TELEGRAM_BOT_TOKEN","").strip()
    admins=admin_ids(os.environ.get("TELEGRAM_ADMIN_IDS",""))
    if not token or not admins:
        log.warning("Telegram bot disabled: configure token and numeric admin IDs")
        # Keep the optional service idle so the same Compose command works.
        while True:
            heartbeat()
            time.sleep(30)
    if not server.API_TOKEN:
        raise SystemExit("MSX authentication must be configured")
    api=Telegram(token)
    offset=None
    delay=1
    while True:
        heartbeat()
        try:
            payload={"timeout":25,"allowed_updates":["message"]}
            if offset is not None:
                payload["offset"]=offset
            updates=api.call("getUpdates",payload,timeout=35)
            delay=1
            for update in updates:
                result=handle_update(update,admins)
                if result:
                    try:
                        api.reply(*result)
                    except (requests.RequestException,RuntimeError,ValueError):
                        log.warning("Telegram reply failed; verify state using /users or /devices")
                offset=update["update_id"]+1
        except (requests.RequestException,RuntimeError,ValueError):
            log.warning("Telegram polling unavailable; retrying")
            time.sleep(delay)
            delay=min(delay*2,60)

if __name__=="__main__":
    main()
