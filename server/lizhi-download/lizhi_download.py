#!/usr/bin/env python3
"""荔枝音乐下载开通后台 + 下载接口（独立端口 3022，只绑本机，nginx 反代）。

流程：用户在 App 点下载 -> 填邮箱走虎皮椒支付（微信/支付宝）->
虎皮椒回调本服务验签 -> 自动按邮箱开通下载 -> App 轮询拿到下载令牌。
微信收款监听（pay-watch，独立端口 3025）命中唯一金额订单后回调
/download-api/paywatch/grant（共享密钥鉴权）-> 按邮箱开通并生成新开通码
-> 邮件发到买家邮箱；邮件失败返回 502，pay-watch 自动重试补发（不重复顺延）。
赞赏+开通码保留为兜底：站长在本后台按邮箱+期限开通，生成开通码发给用户。

虎皮椒密钥（appid/appsecret）由站长登录本后台录入，只存服务器数据库、
永不回显、永不进聊天/仓库；未录入或未设定价时支付入口关闭。

安全：
- 后台密码与音乐站后台同一个（只存 SHA256，见 /etc/lizhi-download.env）。
- 开通码、下载令牌、后台会话都只存 SHA256，原文只出现一次。
- 登录错 5 次锁 15 分钟；开通码兑换限速。
- 下载文件只允许曲库目录清单内的 id，路径做 realpath 校验防穿越。
- 不记录密码、开通码、令牌到日志。
"""
import hashlib
import hmac
import json
import os
import re
import secrets
import smtplib
import ssl
from email.message import EmailMessage
import urllib.request
import urllib.error
import sqlite3
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, urlencode, urlparse

PORT = int(os.environ.get("LIZHI_DOWNLOAD_PORT", "3022"))
DB_PATH = os.environ.get("LIZHI_DOWNLOAD_DB", "/var/lib/lizhi-download/db.sqlite")
MUSIC_ROOT = Path(os.environ.get("LIZHI_MUSIC_ROOT", "/www/wwwroot/hearttrace/music"))
CATALOG_TS = Path(os.environ.get(
    "LIZHI_CATALOG_TS",
    "/www/tingyu-server/src/services/onlineMusic/hearttrace/catalogSnapshot.ts"))
ADMIN_KEY_SHA256 = os.environ.get("LIZHI_ADMIN_KEY_SHA256", "")
# pay-watch 收款监听：共享密钥只存服务器 env，与 /etc/pay-watch.env 同值
PAYWATCH_KEY = os.environ.get("PAY_WATCH_ADMIN_KEY", "")
PAYWATCH_URL = os.environ.get("PAYWATCH_URL", "http://127.0.0.1:3025").rstrip("/")
SESSION_TTL = 7 * 24 * 3600
ALLOWED_DAYS = {0, 30, 90, 365}
EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"  # 去掉易混字符
AUDIO_TYPES = {".mp3": "audio/mpeg", ".flac": "audio/flac", ".m4a": "audio/mp4",
               ".aac": "audio/aac", ".ogg": "audio/ogg", ".wav": "audio/wav",
               ".opus": "audio/opus"}


def sha(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def now() -> int:
    return int(time.time())


def db() -> sqlite3.Connection:
    Path(DB_PATH).parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.executescript("""
    CREATE TABLE IF NOT EXISTS grants(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      email TEXT NOT NULL UNIQUE,
      code_hash TEXT NOT NULL,
      expires_at INTEGER,
      note TEXT NOT NULL DEFAULT '',
      revoked INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      redeemed_at INTEGER
    );
    CREATE TABLE IF NOT EXISTS tokens(
      token_hash TEXT PRIMARY KEY,
      grant_id INTEGER NOT NULL REFERENCES grants(id),
      created_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS admin_sessions(
      token_hash TEXT PRIMARY KEY,
      expires_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS settings(
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS orders(
      trade_order_id TEXT PRIMARY KEY,
      email TEXT NOT NULL,
      amount_cents INTEGER NOT NULL,
      days INTEGER NOT NULL,
      claim_hash TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'pending',
      transaction_id TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL,
      paid_at INTEGER
    );
    CREATE TABLE IF NOT EXISTS attempts(
      key TEXT PRIMARY KEY,
      count INTEGER NOT NULL DEFAULT 0,
      locked_until INTEGER NOT NULL DEFAULT 0,
      window_start INTEGER NOT NULL DEFAULT 0
    );
    """)
    cols = {r["name"] for r in conn.execute("PRAGMA table_info(orders)")}
    if "email_sent" not in cols:
        conn.execute("ALTER TABLE orders ADD COLUMN email_sent INTEGER NOT NULL DEFAULT 0")
    return conn


def make_code() -> str:
    groups = ["".join(secrets.choice(CODE_ALPHABET) for _ in range(4)) for _ in range(3)]
    return "LZ-" + "-".join(groups)


def normalize_code(value: str) -> str:
    return re.sub(r"[^A-Z0-9]", "", value.upper())


def grant_public(row: sqlite3.Row) -> dict:
    expired = row["expires_at"] is not None and row["expires_at"] <= now()
    return {
        "id": row["id"], "email": row["email"],
        "expiresAt": row["expires_at"], "note": row["note"],
        "revoked": bool(row["revoked"]), "expired": expired,
        "createdAt": row["created_at"], "redeemedAt": row["redeemed_at"],
        "status": "已停用" if row["revoked"] else ("已过期" if expired else "已开通"),
    }


_catalog_cache = {"mtime": 0.0, "ids": frozenset()}


def recordings() -> frozenset:
    """曲库清单与音乐站同一份 catalogSnapshot，只允许清单内的 id 下载。"""
    try:
        mtime = CATALOG_TS.stat().st_mtime
    except OSError:
        return frozenset()
    if mtime != _catalog_cache["mtime"]:
        rows = json.loads(CATALOG_TS.read_text().split("=", 1)[1].strip().removesuffix(";"))
        _catalog_cache.update(mtime=mtime,
                              ids=frozenset(r["directory"] + "/" + r["file"] for r in rows))
    return _catalog_cache["ids"]



# ---------- 虎皮椒支付 ----------
XUNHU_API = os.environ.get("XUNHU_API", "https://api.xunhupay.com/payment/do.html")
PUBLIC_BASE = os.environ.get("LIZHI_PUBLIC_BASE", "https://music.xn--1lqq7iexp1vp.com")


def get_setting(conn, key: str) -> str:
    row = conn.execute("SELECT value FROM settings WHERE key=?", (key,)).fetchone()
    return row["value"] if row else ""


def pay_config(conn) -> dict:
    """虎皮椒配置：后台录入，只存服务器。secret 永不对外返回。"""
    try:
        price_cents = int(get_setting(conn, "xunhu_price_cents") or 0)
    except ValueError:
        price_cents = 0
    try:
        days = int(get_setting(conn, "xunhu_days") or 365)
    except ValueError:
        days = 365
    appid = get_setting(conn, "xunhu_appid")
    secret = get_setting(conn, "xunhu_appsecret")
    plans = plan_prices(conn, price_cents, days)
    return {"appid": appid, "secret": secret, "price_cents": price_cents,
            "days": days, "plans": plans,
            "enabled": bool(appid and secret and plans)}


# 开通套餐档位：买家在 App 里选天数，价格只认服务器配置，客户端传的价格一律不理。
PLAN_DAYS = (30, 90, 365, 0)  # 0 = 永久


def plan_prices(conn, price_cents: int, days: int) -> list:
    """各档价格（分）。后台逐档定价（plan_price_<天数>）优先，填 0 表示该档不上架；
    没单独定价的档按基准价/基准天数等比例推算，永久按 3 年计。"""
    base_days = days if days else 365 * 3
    plans = []
    for d in PLAN_DAYS:
        raw = get_setting(conn, f"plan_price_{d}")
        if raw != "":
            try:
                price = int(raw)
            except ValueError:
                price = 0
        elif price_cents > 0:
            equiv = d if d else 365 * 3
            price = max(1, round(price_cents * equiv / base_days))
        else:
            price = 0
        if price > 0:
            plans.append({"days": d, "priceCents": price})
    return plans


def resolve_plan(cfg: dict, body) -> dict | None:
    """下单选档：body 没带 days 用基准档（旧版 App 兼容）；带了必须是已上架档位。"""
    days = body.get("days")
    if days is None:
        for plan in cfg["plans"]:
            if plan["days"] == cfg["days"]:
                return plan
        return cfg["plans"][0] if cfg["plans"] else None
    if type(days) is not int or days not in ALLOWED_DAYS:
        return None
    for plan in cfg["plans"]:
        if plan["days"] == days:
            return plan
    return None


def xunhu_hash(params: dict, secret: str) -> str:
    """虎皮椒签名：非空参数按名 ASCII 排序拼 k=v&...，末尾直接接 appsecret，MD5 小写。"""
    pairs = [f"{k}={params[k]}" for k in sorted(params)
             if k != "hash" and params[k] not in ("", None)]
    return hashlib.md5(("&".join(pairs) + secret).encode()).hexdigest()


def grant_for_payment(conn, email: str, days: int, note: str):
    """支付成功自动开通：已有未过期开通则顺延，停用的恢复。"""
    row = conn.execute("SELECT * FROM grants WHERE email=?", (email,)).fetchone()
    if days == 0:
        expires = None
    elif row and row["expires_at"] is not None and row["expires_at"] > now() and not row["revoked"]:
        expires = row["expires_at"] + days * 86400
    else:
        expires = now() + days * 86400
    if row:
        # 保留原开通码（用户可能还在用），只延期限/恢复
        conn.execute("UPDATE grants SET expires_at=?,note=?,revoked=0,updated_at=? WHERE id=?",
                     (expires, note, now(), row["id"]))
        return row["id"], expires
    code = make_code()
    cur = conn.execute(
        "INSERT INTO grants(email,code_hash,expires_at,note,created_at,updated_at) "
        "VALUES(?,?,?,?,?,?)",
        (email, sha(normalize_code(code)), expires, note, now(), now()))
    return cur.lastrowid, expires


def grant_with_code(conn, email: str, days: int, note: str):
    """收款自动开通：顺延/新开期限，并生成新开通码（旧码与已登录设备作废，
    买家用邮件里的新码在 App 兑换）。返回 (开通码原文, 到期时间)。"""
    row = conn.execute("SELECT * FROM grants WHERE email=?", (email,)).fetchone()
    if days == 0:
        expires = None
    elif row and row["expires_at"] is not None and row["expires_at"] > now() and not row["revoked"]:
        expires = row["expires_at"] + days * 86400
    elif row and row["expires_at"] is None and not row["revoked"]:
        expires = None  # 已是永久，不缩短
    else:
        expires = now() + days * 86400
    code = make_code()
    if row:
        conn.execute(
            "UPDATE grants SET code_hash=?,expires_at=?,note=?,revoked=0,"
            "updated_at=?,redeemed_at=NULL WHERE id=?",
            (sha(normalize_code(code)), expires, note, now(), row["id"]))
        conn.execute("DELETE FROM tokens WHERE grant_id=?", (row["id"],))
    else:
        conn.execute(
            "INSERT INTO grants(email,code_hash,expires_at,note,created_at,updated_at) "
            "VALUES(?,?,?,?,?,?)",
            (email, sha(normalize_code(code)), expires, note, now(), now()))
    return code, expires


def regen_code(conn, email: str):
    """只换新开通码不改期限（邮件补发用）。返回新码原文。"""
    row = conn.execute("SELECT id FROM grants WHERE email=?", (email,)).fetchone()
    if not row:
        return ""
    code = make_code()
    conn.execute("UPDATE grants SET code_hash=?,revoked=0,updated_at=?,redeemed_at=NULL "
                 "WHERE id=?", (sha(normalize_code(code)), now(), row["id"]))
    conn.execute("DELETE FROM tokens WHERE grant_id=?", (row["id"],))
    return code


def send_code_email(email: str, code: str, expires) -> bool:
    """把开通码发到买家邮箱（SMTP 配置只存服务器 env）。失败返回 False，不抛错、不记码。"""
    user = os.environ.get("SMTP_USER", "")
    password = os.environ.get("SMTP_PASSWORD", "")
    if not user or not password or not code:
        return False
    host = os.environ.get("SMTP_HOST", "smtp.gmail.com")
    port = int(os.environ.get("SMTP_PORT", "465"))
    when = "永久有效" if expires is None else (
        "有效期至 " + time.strftime("%Y-%m-%d", time.localtime(expires)))
    msg = EmailMessage()
    msg["From"] = os.environ.get("SMTP_FROM", user)
    msg["To"] = email
    msg["Subject"] = "荔枝音乐 · 下载开通码"
    msg.set_content(
        "付款已收到，荔枝音乐歌曲下载已为你开通。\n\n"
        f"开通码：{code}\n{when}\n\n"
        "在荔枝音乐 App 点下载，输入这个邮箱和开通码即可下载。\n"
        "开通码请勿转发。如非本人付款，请忽略此邮件。")
    try:
        if port == 465:
            ctx = ssl.create_default_context()
            with smtplib.SMTP_SSL(host, port, timeout=15, context=ctx) as smtp:
                smtp.login(user, password)
                smtp.send_message(msg)
        else:
            with smtplib.SMTP(host, port, timeout=15) as smtp:
                if os.environ.get("SMTP_STARTTLS") == "1":
                    smtp.starttls(context=ssl.create_default_context())
                smtp.login(user, password)
                smtp.send_message(msg)
        return True
    except Exception:
        return False


class Handler(BaseHTTPRequestHandler):
    server_version = "LizhiDownload/1.0"

    def log_message(self, *_args):
        pass  # 不记录密码、开通码、令牌

    # ---------- 基础 ----------
    def client_ip(self) -> str:
        return self.headers.get("X-Real-IP") or self.client_address[0]

    def send_json(self, status: int, payload: dict, extra_headers=None):
        body = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "private, no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def read_json(self) -> dict:
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > 65536:
            return {}
        try:
            value = json.loads(self.rfile.read(length))
            return value if isinstance(value, dict) else {}
        except (ValueError, UnicodeDecodeError):
            return {}

    def read_form(self) -> dict:
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > 65536:
            return {}
        raw = self.rfile.read(length).decode("utf-8", "replace")
        return {k: v[0] for k, v in parse_qs(raw).items()}

    def send_text(self, status: int, text: str, content_type="text/plain; charset=utf-8"):
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "private, no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)

    def fail(self, status: int, message: str):
        self.send_json(status, {"ok": False, "error": message})

    # ---------- 限速 ----------
    def attempt_blocked(self, conn, key: str) -> bool:
        row = conn.execute("SELECT locked_until FROM attempts WHERE key=?", (key,)).fetchone()
        return bool(row and row["locked_until"] > now())

    def attempt_fail(self, conn, key: str, limit: int, lock_seconds: int):
        row = conn.execute("SELECT * FROM attempts WHERE key=?", (key,)).fetchone()
        count = (row["count"] + 1) if row and now() - row["window_start"] < lock_seconds else 1
        start = row["window_start"] if row and now() - row["window_start"] < lock_seconds else now()
        locked = now() + lock_seconds if count >= limit else 0
        conn.execute(
            "INSERT INTO attempts(key,count,locked_until,window_start) VALUES(?,?,?,?) "
            "ON CONFLICT(key) DO UPDATE SET count=excluded.count,"
            "locked_until=excluded.locked_until,window_start=excluded.window_start",
            (key, count, locked, start))
        conn.commit()

    def attempt_clear(self, conn, key: str):
        conn.execute("DELETE FROM attempts WHERE key=?", (key,))
        conn.commit()

    # ---------- 后台会话 ----------
    def admin_session_ok(self, conn) -> bool:
        cookie = self.headers.get("Cookie") or ""
        match = re.search(r"(?:^|;\s*)lizhi_admin=([^;]+)", cookie)
        if not match:
            return False
        row = conn.execute(
            "SELECT expires_at FROM admin_sessions WHERE token_hash=?",
            (sha(match.group(1)),)).fetchone()
        return bool(row and row["expires_at"] > now())

    def require_admin(self, conn) -> bool:
        if self.command == "POST" and self.headers.get("X-Requested-With") != "lizhi-admin":
            self.fail(403, "请求不合法")
            return False
        if not self.admin_session_ok(conn):
            self.fail(401, "请先登录后台")
            return False
        return True

    # ---------- 路由 ----------
    def do_GET(self):
        path = urlparse(self.path).path
        if path in ("/download-admin", "/download-admin/"):
            body = ADMIN_HTML.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "private, no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Referrer-Policy", "no-referrer")
            self.end_headers()
            self.wfile.write(body)
        elif path == "/download-api/health":
            self.send_json(200, {"ok": True, "service": "lizhi-download", "port": PORT})
        elif path == "/download-api/status":
            self.handle_status()
        elif path == "/download-api/file":
            self.handle_file()
        elif path == "/download-api/pay/config":
            cfg = pay_config(db())
            self.send_json(200, {"ok": True, "enabled": cfg["enabled"],
                                 "paywatchEnabled": bool(cfg["plans"] and PAYWATCH_KEY),
                                 "priceCents": cfg["price_cents"], "days": cfg["days"],
                                 "plans": cfg["plans"]})
        elif path == "/download-api/pay/return":
            self.send_text(200, "<!DOCTYPE html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">"
                           "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                           "<title>荔枝音乐</title></head><body style=\"font-family:-apple-system,"
                           "'PingFang SC',sans-serif;text-align:center;padding:64px 24px\">"
                           "<h2>支付处理中</h2><p>回到荔枝音乐 App，下载会自动开通。</p>"
                           "</body></html>", "text/html; charset=utf-8")
        elif path == "/download-api/admin/list":
            conn = db()
            if self.require_admin(conn):
                rows = conn.execute("SELECT * FROM grants ORDER BY updated_at DESC").fetchall()
                orders = conn.execute(
                    "SELECT trade_order_id,email,amount_cents,days,status,created_at,paid_at "
                    "FROM orders ORDER BY created_at DESC LIMIT 50").fetchall()
                cfg = pay_config(conn)
                self.send_json(200, {
                    "ok": True, "grants": [grant_public(r) for r in rows],
                    "orders": [dict(r) for r in orders],
                    "pay": {"enabled": cfg["enabled"], "priceCents": cfg["price_cents"],
                            "days": cfg["days"], "plans": cfg["plans"],
                            "appidMasked": (cfg["appid"][:4] + "****" + cfg["appid"][-2:])
                            if len(cfg["appid"]) > 6 else ("已录入" if cfg["appid"] else ""),
                            "secretSet": bool(cfg["secret"])}})
        else:
            self.fail(404, "not_found")

    def do_POST(self):
        path = urlparse(self.path).path
        if path == "/download-api/pay/notify":
            return self.handle_pay_notify(self.read_form())
        body = self.read_json()
        if path == "/download-api/pay/create":
            return self.handle_pay_create(body)
        if path == "/download-api/paywatch/create":
            return self.handle_paywatch_create(body)
        if path == "/download-api/paywatch/grant":
            return self.handle_paywatch_grant(body)
        if path == "/download-api/paywatch/status":
            return self.handle_pay_status(body)
        if path == "/download-api/pay/status":
            return self.handle_pay_status(body)
        if path == "/download-api/admin/login":
            self.handle_login(body)
        elif path == "/download-api/redeem":
            self.handle_redeem(body)
        elif path in ("/download-api/admin/grant", "/download-api/admin/revoke",
                      "/download-api/admin/regenerate", "/download-api/admin/logout",
                      "/download-api/admin/pay-config"):
            conn = db()
            if not self.require_admin(conn):
                return
            if path.endswith("/grant"):
                self.handle_grant(conn, body)
            elif path.endswith("/revoke"):
                self.handle_revoke(conn, body)
            elif path.endswith("/regenerate"):
                self.handle_regenerate(conn, body)
            elif path.endswith("/pay-config"):
                self.handle_pay_config(conn, body)
            else:
                cookie = self.headers.get("Cookie") or ""
                match = re.search(r"(?:^|;\s*)lizhi_admin=([^;]+)", cookie)
                if match:
                    conn.execute("DELETE FROM admin_sessions WHERE token_hash=?",
                                 (sha(match.group(1)),))
                    conn.commit()
                self.send_json(200, {"ok": True},
                               {"Set-Cookie": "lizhi_admin=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Strict"})
        else:
            self.fail(404, "not_found")

    # ---------- 后台 ----------
    def handle_login(self, body):
        conn = db()
        key = "login:" + self.client_ip()
        if self.attempt_blocked(conn, key):
            return self.fail(429, "尝试太多，15 分钟后再试")
        password = str(body.get("password") or "")
        if not ADMIN_KEY_SHA256 or not hmac.compare_digest(sha(password), ADMIN_KEY_SHA256):
            self.attempt_fail(conn, key, limit=5, lock_seconds=900)
            return self.fail(401, "密码不对")
        self.attempt_clear(conn, key)
        token = secrets.token_urlsafe(32)
        conn.execute("INSERT INTO admin_sessions(token_hash,expires_at) VALUES(?,?)",
                     (sha(token), now() + SESSION_TTL))
        conn.execute("DELETE FROM admin_sessions WHERE expires_at<=?", (now(),))
        conn.commit()
        self.send_json(200, {"ok": True}, {
            "Set-Cookie": f"lizhi_admin={token}; Path=/; Max-Age={SESSION_TTL}; "
                          "HttpOnly; Secure; SameSite=Strict"})

    def handle_grant(self, conn, body):
        email = str(body.get("email") or "").strip().lower()
        days = body.get("days")
        note = str(body.get("note") or "").strip()[:100]
        if not EMAIL_RE.match(email):
            return self.fail(400, "邮箱格式不对")
        if days not in ALLOWED_DAYS:
            return self.fail(400, "期限只能选永久/30/90/365 天")
        code = make_code()
        expires = None if days == 0 else now() + days * 86400
        existing = conn.execute("SELECT id FROM grants WHERE email=?", (email,)).fetchone()
        if existing:
            conn.execute(
                "UPDATE grants SET code_hash=?,expires_at=?,note=?,revoked=0,"
                "updated_at=?,redeemed_at=NULL WHERE id=?",
                (sha(normalize_code(code)), expires, note, now(), existing["id"]))
            conn.execute("DELETE FROM tokens WHERE grant_id=?", (existing["id"],))
            grant_id = existing["id"]
        else:
            cur = conn.execute(
                "INSERT INTO grants(email,code_hash,expires_at,note,created_at,updated_at) "
                "VALUES(?,?,?,?,?,?)",
                (email, sha(normalize_code(code)), expires, note, now(), now()))
            grant_id = cur.lastrowid
        conn.commit()
        row = conn.execute("SELECT * FROM grants WHERE id=?", (grant_id,)).fetchone()
        self.send_json(200, {"ok": True, "code": code, "grant": grant_public(row)})

    def handle_revoke(self, conn, body):
        grant_id = body.get("id")
        row = conn.execute("SELECT * FROM grants WHERE id=?", (grant_id,)).fetchone()
        if not row:
            return self.fail(404, "没找到这个开通记录")
        revoked = 0 if row["revoked"] else 1
        conn.execute("UPDATE grants SET revoked=?,updated_at=? WHERE id=?",
                     (revoked, now(), grant_id))
        if revoked:
            conn.execute("DELETE FROM tokens WHERE grant_id=?", (grant_id,))
        conn.commit()
        row = conn.execute("SELECT * FROM grants WHERE id=?", (grant_id,)).fetchone()
        self.send_json(200, {"ok": True, "grant": grant_public(row)})

    def handle_regenerate(self, conn, body):
        grant_id = body.get("id")
        row = conn.execute("SELECT * FROM grants WHERE id=?", (grant_id,)).fetchone()
        if not row:
            return self.fail(404, "没找到这个开通记录")
        code = make_code()
        conn.execute("UPDATE grants SET code_hash=?,revoked=0,updated_at=?,redeemed_at=NULL "
                     "WHERE id=?", (sha(normalize_code(code)), now(), grant_id))
        conn.execute("DELETE FROM tokens WHERE grant_id=?", (grant_id,))
        conn.commit()
        row = conn.execute("SELECT * FROM grants WHERE id=?", (grant_id,)).fetchone()
        self.send_json(200, {"ok": True, "code": code, "grant": grant_public(row)})

    # ---------- 虎皮椒支付 ----------
    def handle_pay_config(self, conn, body):
        """站长在后台录入虎皮椒 appid/appsecret/价格/天数。密钥只存服务器，不回显。"""
        appid = str(body.get("appid") or "").strip()
        secret = str(body.get("appsecret") or "").strip()
        price = body.get("priceCents")
        days = body.get("days")
        if price is not None:
            if not isinstance(price, int) or price < 0 or price > 1000000:
                return self.fail(400, "价格不对（单位：分）")
            conn.execute("INSERT INTO settings(key,value) VALUES('xunhu_price_cents',?) "
                         "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (str(price),))
        if days is not None:
            if days not in ALLOWED_DAYS:
                return self.fail(400, "期限只能选永久/30/90/365 天")
            conn.execute("INSERT INTO settings(key,value) VALUES('xunhu_days',?) "
                         "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (str(days),))
        plans = body.get("plans")
        if plans is not None:
            if not isinstance(plans, dict):
                return self.fail(400, "套餐价格不对")
            for d in PLAN_DAYS:
                if str(d) not in plans:
                    continue
                value = plans[str(d)]
                if type(value) is not int or value < 0 or value > 1000000:
                    return self.fail(400, "套餐价格不对（单位：分，0 表示不上架）")
                conn.execute("INSERT INTO settings(key,value) VALUES(?,?) "
                             "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                             (f"plan_price_{d}", str(value)))
        if appid:
            if not re.fullmatch(r"[A-Za-z0-9_-]{4,64}", appid):
                return self.fail(400, "appid 格式不对")
            conn.execute("INSERT INTO settings(key,value) VALUES('xunhu_appid',?) "
                         "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (appid,))
        if secret:
            if len(secret) < 8 or len(secret) > 128:
                return self.fail(400, "appsecret 长度不对")
            conn.execute("INSERT INTO settings(key,value) VALUES('xunhu_appsecret',?) "
                         "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (secret,))
        conn.commit()
        cfg = pay_config(conn)
        self.send_json(200, {"ok": True, "enabled": cfg["enabled"],
                             "priceCents": cfg["price_cents"], "days": cfg["days"],
                             "plans": cfg["plans"],
                             "secretSet": bool(cfg["secret"])})

    def handle_pay_create(self, body):
        conn = db()
        cfg = pay_config(conn)
        if not cfg["enabled"]:
            return self.fail(503, "支付还没开通，请用赞赏+开通码，或联系站长")
        email = str(body.get("email") or "").strip().lower()
        if not EMAIL_RE.match(email):
            return self.fail(400, "先填邮箱，支付后按邮箱自动开通")
        key = "paycreate:" + self.client_ip()
        if self.attempt_blocked(conn, key):
            return self.fail(429, "下单太频繁，稍后再试")
        plan = resolve_plan(cfg, body)
        if not plan:
            return self.fail(400, "这个开通期限还没上架，换一档试试")
        self.attempt_fail(conn, key, limit=20, lock_seconds=3600)
        order_id = "LZ" + time.strftime("%Y%m%d%H%M%S") + secrets.token_hex(4).upper()
        claim = secrets.token_urlsafe(32)
        conn.execute(
            "INSERT INTO orders(trade_order_id,email,amount_cents,days,claim_hash,created_at) "
            "VALUES(?,?,?,?,?,?)",
            (order_id, email, plan["priceCents"], plan["days"], sha(claim), now()))
        conn.commit()
        params = {
            "version": "1.1",
            "appid": cfg["appid"],
            "trade_order_id": order_id,
            "total_fee": f"{plan['priceCents'] / 100:.2f}",
            "title": "荔枝音乐歌曲下载开通",
            "time": str(now()),
            "notify_url": PUBLIC_BASE + "/download-api/pay/notify",
            "return_url": PUBLIC_BASE + "/download-api/pay/return",
            "nonce_str": secrets.token_hex(8),
            "plugins": "lizhi-music",
            "attach": email,
        }
        params["hash"] = xunhu_hash(params, cfg["secret"])
        try:
            req = urllib.request.Request(
                XUNHU_API, data=urlencode(params).encode(),
                headers={"Content-Type": "application/x-www-form-urlencoded",
                         "User-Agent": "LizhiMusic/1.0"})
            with urllib.request.urlopen(req, timeout=15) as resp:
                result = json.loads(resp.read().decode("utf-8", "replace"))
        except Exception:
            return self.fail(502, "支付下单失败，稍后再试")
        if str(result.get("errcode")) != "0" or not (result.get("url") or result.get("url_qrcode")):
            return self.fail(502, "支付下单失败：" + str(result.get("errmsg") or "渠道返回异常")[:60])
        self.send_json(200, {"ok": True, "orderId": order_id, "claim": claim,
                             "payUrl": result.get("url") or result.get("url_qrcode"),
                             "qrUrl": result.get("url_qrcode") or "",
                             "priceCents": plan["priceCents"], "days": plan["days"]})

    def handle_paywatch_create(self, body):
        """微信收款监听下单：固定价订单（不加尾数），买家扫小号赞赏码付定价、备注填邮箱，
        pay-watch 识别到账后回调 grant 自动开通发码。定价复用后台价格/天数设置。"""
        conn = db()
        cfg = pay_config(conn)
        if not cfg["plans"] or not PAYWATCH_KEY:
            return self.fail(503, "收费还没定，请联系站长")
        plan = resolve_plan(cfg, body)
        if not plan:
            return self.fail(400, "这个开通期限还没上架，换一档试试")
        email = str(body.get("email") or "").strip().lower()
        if not EMAIL_RE.match(email):
            return self.fail(400, "先填邮箱，支付后开通码发到邮箱")
        key = "paycreate:" + self.client_ip()
        if self.attempt_blocked(conn, key):
            return self.fail(429, "下单太频繁，稍后再试")
        self.attempt_fail(conn, key, limit=20, lock_seconds=3600)
        try:
            req = urllib.request.Request(
                PAYWATCH_URL + "/orders",
                data=json.dumps({"email": email, "baseCents": plan["priceCents"],
                                 "days": plan["days"]}).encode(),
                headers={"Content-Type": "application/json",
                         "X-Pay-Watch-Key": PAYWATCH_KEY})
            with urllib.request.urlopen(req, timeout=10) as resp:
                order = json.loads(resp.read().decode("utf-8", "replace"))
        except Exception:
            return self.fail(502, "下单失败，稍后再试")
        trade_id = "PW" + str(order["orderId"])
        conn.execute(
            "INSERT INTO orders(trade_order_id,email,amount_cents,days,claim_hash,created_at) "
            "VALUES(?,?,?,?,?,?)",
            (trade_id, email, int(order["amountCents"]), plan["days"],
             sha(str(order["claim"])), now()))
        conn.commit()
        self.send_json(200, {"ok": True, "orderId": trade_id,
                             "claim": order["claim"],
                             "amountCents": int(order["amountCents"]),
                             "amount": order.get("amount"),
                             "remarkEmail": email,
                             "expiresAt": order.get("expiresAt"),
                             "days": plan["days"]})

    def handle_paywatch_grant(self, body):
        """pay-watch 收款命中回调：按邮箱开通 + 生成开通码 + 邮件发码。
        共享密钥鉴权；按订单幂等，重复回调不重复顺延；邮件没发出去时
        返回 502 让 pay-watch 重试，补发时只换新码不改期限。"""
        if not PAYWATCH_KEY:
            return self.fail(503, "not configured")
        provided = self.headers.get("X-Pay-Watch-Key") or ""
        if not hmac.compare_digest(provided, PAYWATCH_KEY):
            return self.fail(401, "unauthorized")
        email = str(body.get("email") or "").strip().lower()
        days = body.get("days")
        amount = body.get("amountCents")
        order_id = re.sub(r"[^A-Za-z0-9_-]", "", str(body.get("orderId") or ""))[:64]
        txn_id = str(body.get("txnId") or "")[:64]
        if not EMAIL_RE.match(email) or days not in ALLOWED_DAYS \
                or not isinstance(amount, int) or amount <= 0 or not order_id:
            return self.fail(400, "参数不对")
        trade_id = "PW" + order_id
        conn = db()
        order = conn.execute("SELECT * FROM orders WHERE trade_order_id=?",
                             (trade_id,)).fetchone()
        if order and order["status"] == "paid" and order["email_sent"]:
            return self.send_json(200, {"ok": True, "already": True, "emailSent": True})
        if order and order["status"] == "paid":
            # 已开通但邮件没发出去：换新码补发，不重复顺延期限
            code = regen_code(conn, email)
            grant = conn.execute("SELECT expires_at FROM grants WHERE email=?",
                                 (email,)).fetchone()
            expires = grant["expires_at"] if grant else None
            conn.commit()
        else:
            code, expires = grant_with_code(
                conn, email, days, "微信收款 " + (txn_id or trade_id))
            if order:
                conn.execute(
                    "UPDATE orders SET status='paid',paid_at=?,transaction_id=? "
                    "WHERE trade_order_id=?", (now(), txn_id, trade_id))
            else:
                conn.execute(
                    "INSERT INTO orders(trade_order_id,email,amount_cents,days,"
                    "claim_hash,status,transaction_id,created_at,paid_at) "
                    "VALUES(?,?,?,?,?,'paid',?,?,?)",
                    (trade_id, email, amount, days, sha(secrets.token_urlsafe(16)),
                     txn_id, now(), now()))
            conn.commit()
        sent = send_code_email(email, code, expires)
        if sent:
            conn.execute("UPDATE orders SET email_sent=1 WHERE trade_order_id=?",
                         (trade_id,))
            conn.commit()
            return self.send_json(200, {"ok": True, "emailSent": True,
                                        "expiresAt": expires})
        return self.fail(502, "已开通，开通码邮件发送失败，等待重试补发")

    def handle_pay_notify(self, form):
        conn = db()
        cfg = pay_config(conn)
        if not cfg["secret"]:
            return self.send_text(503, "not configured")
        provided = str(form.get("hash") or "")
        if not provided or not hmac.compare_digest(xunhu_hash(form, cfg["secret"]), provided):
            return self.send_text(403, "bad sign")
        if str(form.get("appid") or "") != cfg["appid"]:
            return self.send_text(403, "bad appid")
        if str(form.get("status") or "") != "OD":
            return self.send_text(200, "success")  # 非完成状态不开通，仍确认收到
        order = conn.execute("SELECT * FROM orders WHERE trade_order_id=?",
                             (str(form.get("trade_order_id") or ""),)).fetchone()
        if not order:
            return self.send_text(404, "order not found")
        try:
            paid_cents = round(float(form.get("total_fee") or 0) * 100)
        except ValueError:
            paid_cents = -1
        if paid_cents != order["amount_cents"]:
            return self.send_text(400, "amount mismatch")
        if order["status"] == "paid":
            return self.send_text(200, "success")  # 幂等：重复回调不重复顺延
        grant_for_payment(conn, order["email"], order["days"],
                          "虎皮椒 " + order["trade_order_id"])
        conn.execute("UPDATE orders SET status='paid',paid_at=?,transaction_id=? "
                     "WHERE trade_order_id=?",
                     (now(), str(form.get("transaction_id") or "")[:64],
                      order["trade_order_id"]))
        conn.commit()
        return self.send_text(200, "success")

    def handle_pay_status(self, body):
        conn = db()
        order = conn.execute("SELECT * FROM orders WHERE trade_order_id=?",
                             (str(body.get("orderId") or ""),)).fetchone()
        claim = str(body.get("claim") or "")
        if not order or not hmac.compare_digest(sha(claim), order["claim_hash"]):
            return self.fail(404, "订单不存在")
        if order["status"] != "paid":
            return self.send_json(200, {"ok": True, "paid": False})
        grant = conn.execute("SELECT * FROM grants WHERE email=?",
                             (order["email"],)).fetchone()
        if not grant or grant["revoked"]:
            return self.fail(401, "下载未开通或已停用")
        token = secrets.token_urlsafe(32)
        conn.execute("INSERT INTO tokens(token_hash,grant_id,created_at) VALUES(?,?,?)",
                     (sha(token), grant["id"], now()))
        conn.execute("UPDATE grants SET redeemed_at=? WHERE id=?", (now(), grant["id"]))
        conn.commit()
        self.send_json(200, {"ok": True, "paid": True, "token": token,
                             "email": order["email"], "expiresAt": grant["expires_at"]})

    # ---------- App ----------
    def handle_redeem(self, body):
        conn = db()
        email = str(body.get("email") or "").strip().lower()
        code = normalize_code(str(body.get("code") or ""))
        key = f"redeem:{self.client_ip()}:{email}"
        if self.attempt_blocked(conn, key):
            return self.fail(429, "尝试太多，稍后再试")
        row = conn.execute("SELECT * FROM grants WHERE email=?", (email,)).fetchone()
        valid = bool(row and not row["revoked"]
                     and (row["expires_at"] is None or row["expires_at"] > now())
                     and hmac.compare_digest(sha(code), row["code_hash"]))
        if not valid:
            self.attempt_fail(conn, key, limit=10, lock_seconds=3600)
            return self.fail(401, "邮箱或开通码不对，或已过期/停用")
        self.attempt_clear(conn, key)
        token = secrets.token_urlsafe(32)
        conn.execute("INSERT INTO tokens(token_hash,grant_id,created_at) VALUES(?,?,?)",
                     (sha(token), row["id"], now()))
        conn.execute("UPDATE grants SET redeemed_at=? WHERE id=?", (now(), row["id"]))
        conn.commit()
        self.send_json(200, {"ok": True, "token": token, "email": email,
                             "expiresAt": row["expires_at"]})

    def bearer_grant(self, conn):
        auth = self.headers.get("Authorization") or ""
        if not auth.startswith("Bearer "):
            return None
        row = conn.execute(
            "SELECT g.* FROM tokens t JOIN grants g ON g.id=t.grant_id "
            "WHERE t.token_hash=?", (sha(auth[7:].strip()),)).fetchone()
        if not row or row["revoked"]:
            return None
        if row["expires_at"] is not None and row["expires_at"] <= now():
            return None
        return row

    def handle_status(self):
        conn = db()
        row = self.bearer_grant(conn)
        if not row:
            return self.fail(401, "下载未开通或已过期")
        self.send_json(200, {"ok": True, "active": True, "email": row["email"],
                             "expiresAt": row["expires_at"]})

    def handle_file(self):
        conn = db()
        if not self.bearer_grant(conn):
            return self.fail(401, "下载未开通或已过期")
        recording = (parse_qs(urlparse(self.path).query).get("id") or [""])[0]
        if recording not in recordings():
            return self.fail(404, "没找到这首歌")
        # 曲库文件名本身就带 %20 字面量（如 Hey%20Jude.mp3），不能再解码
        target = (MUSIC_ROOT / recording).resolve()
        if MUSIC_ROOT.resolve() not in target.parents or not target.is_file():
            return self.fail(404, "没找到这首歌")
        size = target.stat().st_size
        start, end, status = 0, size - 1, 200
        match = re.fullmatch(r"bytes=(\d*)-(\d*)", self.headers.get("Range") or "")
        if match and (match.group(1) or match.group(2)):
            if match.group(1):
                start = int(match.group(1))
                end = min(int(match.group(2)) if match.group(2) else size - 1, size - 1)
            else:
                start = max(size - int(match.group(2)), 0)
            if start > end or start >= size:
                return self.fail(416, "invalid_range")
            status = 206
        filename = target.name
        self.send_response(status)
        self.send_header("Content-Type",
                         AUDIO_TYPES.get(target.suffix.lower(), "application/octet-stream"))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Content-Disposition",
                         "attachment; filename*=UTF-8''" + quote(filename))
        self.send_header("Cache-Control", "private, no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        with target.open("rb") as file:
            file.seek(start)
            remaining = end - start + 1
            while remaining > 0:
                chunk = file.read(min(262144, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)


ADMIN_HTML = """<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>荔枝音乐 · 下载开通后台</title>
<style>
*{box-sizing:border-box}body{margin:0;font-family:-apple-system,"PingFang SC",sans-serif;
background:#f6f4f2;color:#1c1a19;padding:20px 16px 48px}
main{max-width:640px;margin:0 auto}h1{font-size:24px;margin:8px 0 4px}
.sub{color:#8a817c;font-size:14px;margin-bottom:20px}
.card{background:#fff;border-radius:18px;padding:18px;margin-bottom:14px;
box-shadow:0 2px 14px rgba(60,30,20,.06)}
label{display:block;font-size:13px;color:#8a817c;margin:12px 0 6px}
input,select{width:100%;height:48px;border:1px solid #e6ded9;border-radius:12px;
padding:0 14px;font-size:16px;background:#fff;color:#1c1a19}
button{border:0;border-radius:999px;height:48px;padding:0 20px;font-size:15px;
font-weight:600;cursor:pointer}
.primary{background:#d92632;color:#fff;width:100%;margin-top:16px}
.ghost{background:#f1ebe7;color:#1c1a19;height:38px;font-size:13px;padding:0 14px}
.danger{background:#fdecec;color:#c81e2b;height:38px;font-size:13px;padding:0 14px}
.row{display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.grant{padding:14px 0;border-bottom:1px solid #f0e9e4}.grant:last-child{border:0}
.email{font-weight:600;word-break:break-all}.meta{color:#8a817c;font-size:13px;margin:4px 0 10px}
.pill{display:inline-block;padding:2px 10px;border-radius:999px;font-size:12px;font-weight:600}
.ok{background:#e7f6ec;color:#177245}.off{background:#fdecec;color:#c81e2b}
.code{font-size:22px;font-weight:700;letter-spacing:1px;background:#fff7e8;
border:1px dashed #e8b34b;border-radius:12px;padding:14px;text-align:center;margin:12px 0}
.msg{font-size:14px;margin-top:12px;min-height:20px}.err{color:#c81e2b}.good{color:#177245}
.hidden{display:none}.top{display:flex;justify-content:space-between;align-items:center}
</style></head><body><main>
<div class="top"><div><h1>荔枝音乐</h1><div class="sub">下载开通后台</div></div>
<button id="logout" class="ghost hidden">退出</button></div>

<section id="loginCard" class="card">
<label for="password">后台密码（和音乐站后台同一个）</label>
<input id="password" type="password" autocomplete="current-password">
<button id="login" class="primary">登录</button><div id="loginMsg" class="msg"></div>
</section>

<section id="panel" class="hidden">
<div class="card"><strong>开通下载</strong>
<label for="email">用户邮箱（App 里填的那个）</label>
<input id="email" type="email" inputmode="email" placeholder="name@example.com">
<label for="days">期限</label>
<select id="days"><option value="0">永久</option><option value="30">30 天</option>
<option value="90">90 天</option><option value="365">365 天</option></select>
<label for="note">备注（可选，如赞赏单号）</label>
<input id="note" type="text" placeholder="可选">
<button id="grant" class="primary">开通并生成开通码</button>
<div id="codeBox" class="hidden"><div class="code" id="codeText"></div>
<button id="copy" class="ghost">复制开通码发给用户</button>
<div class="meta">用户在 App 点下载，输入邮箱+开通码即可下载。重复开通同一邮箱会换新码，旧码作废。</div></div>
<div id="grantMsg" class="msg"></div></div>

<div class="card"><strong>支付定价（微信赞赏自动开通 / 虎皮椒）</strong>
<div class="meta" id="payState" style="margin-top:8px">读取中…</div>
<label for="payAppid">虎皮椒 appid（支付渠道 ID）</label>
<input id="payAppid" type="text" autocomplete="off" placeholder="在虎皮椒后台「我的支付渠道」里">
<label for="paySecret">虎皮椒 appsecret（只存服务器，不回显；留空不改）</label>
<input id="paySecret" type="password" autocomplete="new-password" placeholder="留空表示不修改">
<label for="payPrice">价格（元）</label>
<input id="payPrice" type="number" min="0" step="0.01" inputmode="decimal" placeholder="如 9.90">
<label for="payDays">基准期限（旧版 App 默认档）</label>
<select id="payDays"><option value="0">永久</option><option value="30">30 天</option>
<option value="90">90 天</option><option value="365" selected>365 天</option></select>
<label>套餐价格（元，买家在 App 里选天数；填 0 表示该档不上架）</label>
<label for="plan30">30 天（元）</label>
<input id="plan30" type="number" min="0" step="0.01" inputmode="decimal">
<label for="plan90">90 天（元）</label>
<input id="plan90" type="number" min="0" step="0.01" inputmode="decimal">
<label for="plan365">365 天（元）</label>
<input id="plan365" type="number" min="0" step="0.01" inputmode="decimal">
<label for="plan0">永久（元）</label>
<input id="plan0" type="number" min="0" step="0.01" inputmode="decimal">
<button id="paySave" class="primary">保存支付配置</button>
<div class="meta">回调地址已内置：https://music.xn--1lqq7iexp1vp.com/download-api/pay/notify<br>
用户在 App 填邮箱付款，回调验签通过后自动按邮箱开通；赞赏+开通码仍可兜底。</div>
<div id="payMsg" class="msg"></div></div>

<div class="card"><strong>支付订单</strong><div id="orders"></div></div>

<div class="card"><strong>已开通名单</strong><div id="list"></div></div>
</section></main>
<script>
const $=id=>document.getElementById(id);
async function api(path,body){
  const r=await fetch(path,{method:body?'POST':'GET',
    headers:{'Content-Type':'application/json','X-Requested-With':'lizhi-admin'},
    body:body?JSON.stringify(body):undefined});
  const d=await r.json().catch(()=>({}));
  if(!r.ok) throw new Error(d.error||'请求失败');
  return d;
}
function fmt(ts){return ts?new Date(ts*1000).toLocaleDateString('zh-CN'):'永久'}
function esc(s){const d=document.createElement('div');d.textContent=s;return d.innerHTML}
async function load(){
  try{
    const d=await api('/download-api/admin/list');
    $('loginCard').classList.add('hidden');$('panel').classList.remove('hidden');
    $('logout').classList.remove('hidden');
    const pay=d.pay||{};
    $('payState').textContent=pay.enabled
      ?('已启用：¥'+(pay.priceCents/100).toFixed(2)+' / '+(pay.days?pay.days+' 天':'永久')
        +'，appid '+pay.appidMasked+'，appsecret 已录入')
      :('未启用'+(pay.appidMasked?'，appid '+pay.appidMasked:'')
        +(pay.secretSet?'，appsecret 已录入':'，appsecret 未录入')
        +(pay.priceCents?'，价格 ¥'+(pay.priceCents/100).toFixed(2):'，价格未设'));
    if(pay.priceCents) $('payPrice').value=(pay.priceCents/100).toFixed(2);
    $('payDays').value=String(pay.days??365);
    for(const d of [30,90,365,0]){const pl=(pay.plans||[]).find(x=>x.days===d);
      $('plan'+d).value=pl?(pl.priceCents/100).toFixed(2):'0.00';}
    $('orders').innerHTML=(d.orders&&d.orders.length)?d.orders.map(o=>`
      <div class="grant"><div class="row"><span class="email">${esc(o.email)}</span>
      <span class="pill ${o.status==='paid'?'ok':'off'}">${o.status==='paid'?'已支付':'待支付'}</span></div>
      <div class="meta">¥${(o.amount_cents/100).toFixed(2)} · ${o.days?o.days+' 天':'永久'} · ${esc(o.trade_order_id)}</div></div>`).join('')
      :'<div class="meta" style="margin-top:12px">还没有支付订单</div>';
    $('list').innerHTML=d.grants.length?d.grants.map(g=>`
      <div class="grant"><div class="row"><span class="email">${esc(g.email)}</span>
      <span class="pill ${g.status==='已开通'?'ok':'off'}">${g.status}</span></div>
      <div class="meta">到期：${fmt(g.expiresAt)}${g.note?' · '+esc(g.note):''}
      ${g.redeemedAt?' · 已在 App 开通':' · 还没在 App 输入开通码'}</div>
      <div class="row"><button class="ghost" onclick="regen(${g.id})">重发开通码</button>
      <button class="${g.revoked?'ghost':'danger'}" onclick="revoke(${g.id})">
      ${g.revoked?'恢复开通':'停用'}</button></div></div>`).join('')
      :'<div class="meta" style="margin-top:12px">还没有开通记录</div>';
  }catch(e){/* 未登录，停在登录卡 */}
}
function showCode(code){$('codeText').textContent=code;$('codeBox').classList.remove('hidden')}
async function regen(id){try{const d=await api('/download-api/admin/regenerate',{id});
  showCode(d.code);$('grantMsg').textContent='新开通码已生成，旧码和已登录设备作废';
  $('grantMsg').className='msg good';load();}catch(e){alert(e.message)}}
async function revoke(id){try{await api('/download-api/admin/revoke',{id});load();}
  catch(e){alert(e.message)}}
$('login').onclick=async()=>{try{await api('/download-api/admin/login',
  {password:$('password').value});$('password').value='';load();}
  catch(e){$('loginMsg').textContent=e.message;$('loginMsg').className='msg err'}};
$('password').addEventListener('keydown',e=>{if(e.key==='Enter')$('login').click()});
$('logout').onclick=async()=>{await api('/download-api/admin/logout',{});location.reload()};
$('grant').onclick=async()=>{try{
  const d=await api('/download-api/admin/grant',{email:$('email').value,
    days:Number($('days').value),note:$('note').value});
  showCode(d.code);$('grantMsg').textContent='已开通：'+d.grant.email;
  $('grantMsg').className='msg good';load();
}catch(e){$('grantMsg').textContent=e.message;$('grantMsg').className='msg err'}};
$('paySave').onclick=async()=>{try{
  const price=Math.round(parseFloat($('payPrice').value||'0')*100);
  const plans={};for(const d of [30,90,365,0])
    plans[d]=Math.round(parseFloat($('plan'+d).value||'0')*100);
  const d=await api('/download-api/admin/pay-config',{appid:$('payAppid').value.trim(),
    appsecret:$('paySecret').value.trim(),priceCents:price,days:Number($('payDays').value),
    plans});
  $('paySecret').value='';$('payAppid').value='';
  $('payMsg').textContent=d.enabled?'支付已启用，用户付款后自动开通':'已保存，还差配置才启用';
  $('payMsg').className='msg good';load();
}catch(e){$('payMsg').textContent=e.message;$('payMsg').className='msg err'}};
$('copy').onclick=async()=>{await navigator.clipboard.writeText($('codeText').textContent);
  $('copy').textContent='已复制';setTimeout(()=>$('copy').textContent='复制开通码发给用户',1500)};
load();
</script></body></html>"""


if __name__ == "__main__":
    if not ADMIN_KEY_SHA256:
        raise SystemExit("LIZHI_ADMIN_KEY_SHA256 未设置，拒绝启动")
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
