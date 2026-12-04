"""账号与登录：校验 Apple 登录凭证，管理账号和会话 token。

登录流程（Sign in with Apple）：
    1. App 调起苹果授权，拿到 identity token（Apple 签发的 RS256 JWT）。
    2. 服务端从 https://appleid.apple.com/auth/keys 拉公钥验签，并核对
       iss / aud / exp。JWT 里的 sub 是苹果账号在本 App 的稳定标识，
       按它做「找到或创建账号」，保证每个苹果账号对应一个独立账号。
    3. 签发一个随机会话 token 给 App，有效期一个月。
       有效期内任何一次带 token 的请求都会把有效期顺延一个月（滑动续期）。
       超过一个月没用或手动退出登录后，token 失效，需要重新授权登录。

只用标准库实现，不引入第三方依赖。RSA 验签是纯 Python 的
PKCS#1 v1.5 验证（验签不涉及私钥，无侧信道顾虑）。
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import secrets
import sqlite3
import threading
import time
import urllib.request

APPLE_KEYS_URL = "https://appleid.apple.com/auth/keys"
APPLE_ISSUER = "https://appleid.apple.com"
JWKS_CACHE_SECONDS = 3600
SESSION_TTL_SECONDS = 30 * 24 * 3600  # 会话有效期：一个月

# SHA-256 的 DigestInfo 前缀，PKCS#1 v1.5 验签用
_SHA256_DIGEST_INFO_PREFIX = bytes.fromhex("3031300d060960864801650304020105000420")


class AuthError(Exception):
    """登录凭证校验失败。"""


# ------------------------------------------------------------ JWT / RSA 验签


def _b64url_decode(data: str) -> bytes:
    padding = "=" * (-len(data) % 4)
    return base64.urlsafe_b64decode(data + padding)


_jwks_cache: dict | None = None
_jwks_fetched_at = 0.0
_jwks_lock = threading.Lock()


def _apple_keys() -> list[dict]:
    """拉取并缓存 Apple 的公钥集合（JWKS），缓存一小时。"""
    global _jwks_cache, _jwks_fetched_at
    with _jwks_lock:
        if _jwks_cache is not None and time.monotonic() - _jwks_fetched_at < JWKS_CACHE_SECONDS:
            return _jwks_cache
        request = urllib.request.Request(APPLE_KEYS_URL, headers={"User-Agent": "wealthaide/1.0"})
        with urllib.request.urlopen(request, timeout=10) as response:
            keys = json.loads(response.read())["keys"]
        _jwks_cache = keys
        _jwks_fetched_at = time.monotonic()
        return keys


def _rsa_pkcs1_verify(modulus: bytes, exponent: bytes, message: bytes, signature: bytes) -> bool:
    """纯 Python 的 RS256（PKCS#1 v1.5）验签。"""
    n = int.from_bytes(modulus, "big")
    e = int.from_bytes(exponent, "big")
    s = int.from_bytes(signature, "big")
    k = (n.bit_length() + 7) // 8
    if len(signature) != k or s >= n:
        return False
    em = pow(s, e, n).to_bytes(k, "big")
    digest = hashlib.sha256(message).digest()
    t = _SHA256_DIGEST_INFO_PREFIX + digest
    padding_len = k - len(t) - 3
    if padding_len < 0:
        return False
    expected = b"\x00\x01" + b"\xff" * padding_len + b"\x00" + t
    return hmac.compare_digest(em, expected)


def verify_apple_identity_token(token: str, audience: str) -> dict:
    """校验 Apple 签发的 identity token，返回其 claims。校验失败抛 AuthError。"""
    try:
        header_b64, payload_b64, signature_b64 = token.split(".")
        header = json.loads(_b64url_decode(header_b64))
        claims = json.loads(_b64url_decode(payload_b64))
        signature = _b64url_decode(signature_b64)
    except (ValueError, json.JSONDecodeError):
        raise AuthError("identity token 格式不对")

    if header.get("alg") != "RS256":
        raise AuthError("identity token 签名算法不对")
    keys = _apple_keys()
    key = next((k for k in keys if k.get("kid") == header.get("kid")), None)
    if key is None:
        raise AuthError("找不到匹配的 Apple 公钥")
    if not _rsa_pkcs1_verify(_b64url_decode(key["n"]), _b64url_decode(key["e"]),
                             f"{header_b64}.{payload_b64}".encode(), signature):
        raise AuthError("identity token 签名验证失败")

    if claims.get("iss") != APPLE_ISSUER:
        raise AuthError("identity token 签发方不对")
    if claims.get("aud") != audience:
        raise AuthError("identity token 不属于本 App")
    if float(claims.get("exp", 0)) < time.time():
        raise AuthError("identity token 已过期")
    if not claims.get("sub"):
        raise AuthError("identity token 缺少用户标识")
    return claims


# ------------------------------------------------------------ 账号与会话存储


class AccountStore:
    """sqlite 存账号和会话。Apple 账号的 sub 对应唯一账号，数据按账号隔离。"""

    def __init__(self, db_path: str):
        self._conn = sqlite3.connect(db_path, check_same_thread=False)
        self._lock = threading.Lock()
        with self._lock:
            self._conn.executescript("""
                CREATE TABLE IF NOT EXISTS accounts (
                    id         TEXT PRIMARY KEY,
                    apple_sub  TEXT UNIQUE NOT NULL,
                    name       TEXT,
                    created_at INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS sessions (
                    token      TEXT PRIMARY KEY,
                    account_id TEXT NOT NULL REFERENCES accounts(id),
                    expires_at INTEGER NOT NULL,
                    created_at INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS sessions_account ON sessions(account_id);
                CREATE TABLE IF NOT EXISTS watchlist_items (
                    account_id  TEXT NOT NULL,
                    security_id TEXT NOT NULL,
                    name        TEXT NOT NULL DEFAULT '',
                    type_name   TEXT NOT NULL DEFAULT '',
                    position    INTEGER NOT NULL,
                    updated_at  INTEGER NOT NULL,
                    PRIMARY KEY (account_id, security_id)
                );
                CREATE TABLE IF NOT EXISTS trade_records (
                    account_id  TEXT NOT NULL,
                    record_id   TEXT NOT NULL,
                    side        TEXT NOT NULL,
                    security_id TEXT NOT NULL,
                    manual      INTEGER NOT NULL DEFAULT 0,
                    name        TEXT NOT NULL DEFAULT '',
                    quantity    REAL NOT NULL,
                    price       REAL NOT NULL,
                    currency    TEXT NOT NULL DEFAULT 'CNY',
                    fee         REAL NOT NULL DEFAULT 0,
                    category    TEXT NOT NULL DEFAULT '',
                    traded_at   INTEGER NOT NULL,
                    created_at  INTEGER NOT NULL,
                    PRIMARY KEY (account_id, record_id)
                );
                CREATE TABLE IF NOT EXISTS portfolios (
                    account_id   TEXT NOT NULL,
                    portfolio_id TEXT NOT NULL,
                    name         TEXT NOT NULL DEFAULT '',
                    security_ids TEXT NOT NULL DEFAULT '[]',
                    thresholds   TEXT NOT NULL DEFAULT '{}',
                    position     INTEGER NOT NULL,
                    PRIMARY KEY (account_id, portfolio_id)
                );
                CREATE TABLE IF NOT EXISTS holding_order (
                    account_id  TEXT NOT NULL,
                    security_id TEXT NOT NULL,
                    position    INTEGER NOT NULL,
                    PRIMARY KEY (account_id, security_id)
                );
                CREATE TABLE IF NOT EXISTS manual_price_records (
                    account_id  TEXT NOT NULL,
                    security_id TEXT NOT NULL,
                    date        TEXT NOT NULL,
                    price       REAL NOT NULL,
                    PRIMARY KEY (account_id, security_id, date)
                );
            """)
            self._conn.commit()

    def find_or_create_account(self, apple_sub: str, name: str | None) -> dict:
        """按 Apple sub 找账号，没有就建一个。保证每个苹果账号一个独立账号。"""
        with self._lock:
            row = self._conn.execute(
                "SELECT id, apple_sub, name, created_at FROM accounts WHERE apple_sub = ?",
                (apple_sub,)).fetchone()
            if row is None:
                account_id = secrets.token_hex(16)
                self._conn.execute(
                    "INSERT INTO accounts (id, apple_sub, name, created_at) VALUES (?, ?, ?, ?)",
                    (account_id, apple_sub, name, int(time.time())))
                self._conn.commit()
                row = (account_id, apple_sub, name, int(time.time()))
            elif name and row[2] != name:
                self._conn.execute("UPDATE accounts SET name = ? WHERE id = ?", (name, row[0]))
                self._conn.commit()
                row = (row[0], row[1], name, row[3])
        return {"id": row[0], "name": row[2]}

    def issue_session(self, account_id: str) -> tuple[str, int]:
        """签发会话 token，有效期一个月。"""
        token = secrets.token_hex(32)
        expires_at = int(time.time()) + SESSION_TTL_SECONDS
        with self._lock:
            self._conn.execute(
                "INSERT INTO sessions (token, account_id, expires_at, created_at) VALUES (?, ?, ?, ?)",
                (token, account_id, expires_at, int(time.time())))
            self._conn.commit()
        return token, expires_at

    def validate_session(self, token: str) -> tuple[dict, int] | None:
        """校验会话 token。有效则滑动续期一个月并返回 (账号, 新到期时间)，否则 None。"""
        now = int(time.time())
        with self._lock:
            row = self._conn.execute(
                """SELECT a.id, a.name, s.expires_at FROM sessions s
                       JOIN accounts a ON a.id = s.account_id WHERE s.token = ?""",
                (token,)).fetchone()
            if row is None:
                return None
            if row[2] < now:
                self._conn.execute("DELETE FROM sessions WHERE token = ?", (token,))
                self._conn.commit()
                return None
            new_expires = now + SESSION_TTL_SECONDS
            self._conn.execute("UPDATE sessions SET expires_at = ? WHERE token = ?",
                               (new_expires, token))
            self._conn.commit()
        return {"id": row[0], "name": row[1]}, new_expires

    def revoke_session(self, token: str) -> None:
        """手动退出登录：删掉会话，下次必须重新授权。"""
        with self._lock:
            self._conn.execute("DELETE FROM sessions WHERE token = ?", (token,))
            self._conn.commit()

    # ------------------------------------------------------------ 关注列表

    def get_watchlist(self, account_id: str) -> list[dict]:
        """取一个账号的关注列表，按手动调整过的顺序返回。"""
        with self._lock:
            rows = self._conn.execute(
                """SELECT security_id, name, type_name FROM watchlist_items
                       WHERE account_id = ? ORDER BY position""",
                (account_id,)).fetchall()
        return [{"id": row[0], "name": row[1], "typeName": row[2]} for row in rows]

    def replace_watchlist(self, account_id: str, items: list[dict]) -> None:
        """整体替换一个账号的关注列表（新增、删除、排序都走这里）。"""
        now = int(time.time())
        with self._lock:
            self._conn.execute("DELETE FROM watchlist_items WHERE account_id = ?", (account_id,))
            self._conn.executemany(
                """INSERT INTO watchlist_items
                       (account_id, security_id, name, type_name, position, updated_at)
                       VALUES (?, ?, ?, ?, ?, ?)""",
                [(account_id, item["id"], item["name"], item["typeName"], index, now)
                 for index, item in enumerate(items)])
            self._conn.commit()

    # ------------------------------------------------------------ 交易记录

    def get_trades(self, account_id: str) -> list[dict]:
        """取一个账号的全部交易记录，按交易时间从近到远返回。"""
        with self._lock:
            rows = self._conn.execute(
                """SELECT record_id, side, security_id, manual, name, quantity, price,
                          currency, fee, category, traded_at
                       FROM trade_records WHERE account_id = ?
                       ORDER BY traded_at DESC, created_at DESC""",
                (account_id,)).fetchall()
        return [{
            "id": row[0], "side": row[1], "securityId": row[2], "manual": bool(row[3]),
            "name": row[4], "quantity": row[5], "price": row[6], "currency": row[7],
            "fee": row[8], "category": row[9], "tradedAt": row[10],
        } for row in rows]

    def replace_trades(self, account_id: str, items: list[dict]) -> None:
        """整体替换一个账号的交易记录（新增、删除、修改都走这里）。"""
        now = int(time.time())
        with self._lock:
            self._conn.execute("DELETE FROM trade_records WHERE account_id = ?", (account_id,))
            self._conn.executemany(
                """INSERT INTO trade_records
                       (account_id, record_id, side, security_id, manual, name, quantity,
                        price, currency, fee, category, traded_at, created_at)
                       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                [(account_id, item["id"], item["side"], item["securityId"], int(item["manual"]),
                  item["name"], item["quantity"], item["price"], item["currency"],
                  item["fee"], item["category"], item["tradedAt"], now)
                 for item in items])
            self._conn.commit()

    # ------------------------------------------------------------ 投资组合

    def get_portfolios(self, account_id: str) -> list[dict]:
        """取一个账号的全部投资组合，按手动调整过的顺序返回。"""
        with self._lock:
            rows = self._conn.execute(
                """SELECT portfolio_id, name, security_ids, thresholds FROM portfolios
                       WHERE account_id = ? ORDER BY position""",
                (account_id,)).fetchall()
        return [{
            "id": row[0], "name": row[1],
            "securityIds": json.loads(row[2]), "thresholds": json.loads(row[3]),
        } for row in rows]

    def replace_portfolios(self, account_id: str, items: list[dict]) -> None:
        """整体替换一个账号的投资组合（新增、删除、排序、修改都走这里）。"""
        with self._lock:
            self._conn.execute("DELETE FROM portfolios WHERE account_id = ?", (account_id,))
            self._conn.executemany(
                """INSERT INTO portfolios
                       (account_id, portfolio_id, name, security_ids, thresholds, position)
                       VALUES (?, ?, ?, ?, ?, ?)""",
                [(account_id, item["id"], item["name"],
                  json.dumps(item["securityIds"], ensure_ascii=False),
                  json.dumps(item["thresholds"], ensure_ascii=False), index)
                 for index, item in enumerate(items)])
            self._conn.commit()

    # ------------------------------------------------------------ 持仓排序

    def get_holding_order(self, account_id: str) -> list[str]:
        """取一个账号的持仓排序，按手动调整过的顺序返回。"""
        with self._lock:
            rows = self._conn.execute(
                """SELECT security_id FROM holding_order
                       WHERE account_id = ? ORDER BY position""",
                (account_id,)).fetchall()
        return [row[0] for row in rows]

    def replace_holding_order(self, account_id: str, items: list[str]) -> None:
        """整体替换一个账号的持仓排序（只存有序的标的 id 列表）。"""
        with self._lock:
            self._conn.execute("DELETE FROM holding_order WHERE account_id = ?", (account_id,))
            self._conn.executemany(
                """INSERT INTO holding_order (account_id, security_id, position)
                       VALUES (?, ?, ?)""",
                [(account_id, security_id, index) for index, security_id in enumerate(items)])
            self._conn.commit()

    # ------------------------------------------------------------ 手动标的价格记录

    def get_manual_prices(self, account_id: str) -> list[dict]:
        """取一个账号的全部手动标的价格记录，按标的 id 和日期升序返回。"""
        with self._lock:
            rows = self._conn.execute(
                """SELECT security_id, date, price FROM manual_price_records
                       WHERE account_id = ? ORDER BY security_id, date""",
                (account_id,)).fetchall()
        return [{"securityId": row[0], "date": row[1], "price": row[2]} for row in rows]

    def replace_manual_prices(self, account_id: str, items: list[dict]) -> None:
        """整体替换一个账号的手动标的价格记录（新增、删除都走这里）。"""
        with self._lock:
            self._conn.execute(
                "DELETE FROM manual_price_records WHERE account_id = ?", (account_id,))
            self._conn.executemany(
                """INSERT INTO manual_price_records (account_id, security_id, date, price)
                       VALUES (?, ?, ?, ?)""",
                [(account_id, item["securityId"], item["date"], item["price"])
                 for item in items])
            self._conn.commit()


def demo_account() -> dict:
    """演示账号：无密码，所有用户共用同一个演示身份。"""
    return {"id": "demo", "name": "演示账号"}


def default_db_path() -> str:
    path = os.environ.get("WEALTHAIDE_DB", "/var/lib/wealthaide/accounts.db")
    directory = os.path.dirname(path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    return path
