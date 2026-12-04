"""WealthAide 服务端：App 只访问这里，由这里去请求各行情数据源。

接口（除 /healthz 外都需要请求头 X-API-Key）：
    GET  /healthz                                  存活检查
    POST /api/v1/auth/apple                        Apple 登录：校验 identity token，返回会话 token
    GET  /api/v1/auth/me                           查询当前登录账号和会话有效期
    POST /api/v1/auth/logout                       退出登录，作废会话 token
    GET  /api/v1/search?q=600519                   按代码或名称查询候选标的
    GET  /api/v1/quote?id=SH.600519                查询一个标的的最新报价
    GET  /api/v1/quotes?ids=SH.600519,HK.00700     一次查询多个标的的最新报价
    GET  /api/v1/watchlist                         查询当前账号的关注列表（有序）
    PUT  /api/v1/watchlist                         整体替换当前账号的关注列表
    GET  /api/v1/trades                            查询当前账号的交易记录（按时间从近到远）
    PUT  /api/v1/trades                            整体替换当前账号的交易记录
    GET  /api/v1/portfolios                        查询当前账号的投资组合（组合分析用）
    PUT  /api/v1/portfolios                        整体替换当前账号的投资组合
    GET  /api/v1/holding-order                     查询当前账号的持仓排序（有序标的 id 列表）
    PUT  /api/v1/holding-order                     整体替换当前账号的持仓排序
    GET  /api/v1/manual-prices                     查询当前账号的手动标的价格记录
    PUT  /api/v1/manual-prices                     整体替换当前账号的手动标的价格记录
    GET  /api/v1/fx                                最新汇率（人民币为基准，含 USD、HKD）
    GET  /api/v1/dividends?ids=SH.600519,US.AAPL   查询多个标的的历史现金分红事件（除息日、每股金额）
    GET  /api/v1/history?id=SH.600519&granularity=day|month  查询一个标的的历史收盘价（日线约 19 个月，月线最长约 30 年）

标的 ID 格式为「市场.代码」，见 sources.py 开头的说明（SH/SZ/BJ/HK/US/OF）。

X-API-Key 可以是演示口令（demo 账号，所有用户共用），也可以是 Apple 登录后
签发的会话 token（每个苹果账号一个独立账号，有效期一个月，滑动续期）。
带会话 token 的响应会带 X-Token-Expires 头（Unix 秒），供 App 更新有效期。

配置通过环境变量传入：
    WEALTHAIDE_DEMO_TOKEN  演示账户的访问口令（必填），直接内置在 App 里
    WEALTHAIDE_HOST        监听地址，默认 127.0.0.1
    WEALTHAIDE_PORT        监听端口，默认 8700
    WEALTHAIDE_APPLE_AUD   Apple 登录的 aud（App 的 Bundle ID），必填
    WEALTHAIDE_DB          账号数据库路径，默认 /var/lib/wealthaide/accounts.db
"""
from __future__ import annotations

import hmac
import json
import logging
import os
import re
import threading
import time
import urllib.parse
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import sources

import auth
import dividends

log = logging.getLogger("wealthaide")

QUOTE_CACHE_SECONDS = 10
SEARCH_CACHE_SECONDS = 600
FX_CACHE_SECONDS = 300
HISTORY_CACHE_SECONDS = 6 * 3600  # 历史收盘价很少变化，缓存 6 小时
MAX_CACHE_ENTRIES = 2000
MAX_QUOTES_PER_REQUEST = 100
MAX_WATCHLIST_ITEMS = 200
MAX_TRADE_ITEMS = 5000
MAX_PORTFOLIOS = 50
MAX_PORTFOLIO_MEMBERS = 200
MAX_HOLDING_ORDER_ITEMS = 1000
MAX_MANUAL_PRICE_ITEMS = 5000
MAX_NAME_LENGTH = 64
MAX_TYPE_NAME_LENGTH = 32
MAX_RECORD_ID_LENGTH = 64
MAX_SECURITY_ID_LENGTH = 64
MAX_TRADE_TIME = 4102416000  # 2100-01-01，交易时间的上限
MAX_THRESHOLD_PERCENT = 100  # 组合分析的类别占比阈值上限（%）

TRADE_SIDES = ("buy", "sell", "dividend")
TRADE_CURRENCIES = ("USD", "HKD", "CNY")
TRADE_CATEGORIES = ("债券基金", "稳健股票", "高成长股票", "黄金", "私募", "现金")

_PRICE_DATE_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}$")
MAX_PRICE_DATE = "2100-12-31"  # 价格记录日期的上限


def _valid_price_date(value: str) -> bool:
    """价格记录的日期是否是合法的 yyyy-mm-dd（且在合理范围内）。"""
    if not _PRICE_DATE_PATTERN.match(value) or value > MAX_PRICE_DATE:
        return False
    try:
        datetime.strptime(value, "%Y-%m-%d")
    except ValueError:
        return False
    return True


class TTLCache:
    """带过期时间的内存缓存，避免短时间内对上游重复请求。"""

    def __init__(self, ttl_seconds: int, max_entries: int = MAX_CACHE_ENTRIES):
        self._ttl = ttl_seconds
        self._max = max_entries
        self._lock = threading.Lock()
        self._data: dict[str, tuple[float, object]] = {}

    def get(self, key: str):
        with self._lock:
            entry = self._data.get(key)
            if entry is None:
                return None
            expires, value = entry
            if expires < time.monotonic():
                self._data.pop(key, None)
                return None
            return value

    def put(self, key: str, value) -> None:
        with self._lock:
            if len(self._data) >= self._max:
                self._data.clear()
            self._data[key] = (time.monotonic() + self._ttl, value)


QUOTE_CACHE = TTLCache(QUOTE_CACHE_SECONDS)
SEARCH_CACHE = TTLCache(SEARCH_CACHE_SECONDS)
FX_CACHE = TTLCache(FX_CACHE_SECONDS)
HISTORY_CACHE = TTLCache(HISTORY_CACHE_SECONDS)

DEMO_TOKEN = os.environ.get("WEALTHAIDE_DEMO_TOKEN", "")
APPLE_AUD = os.environ.get("WEALTHAIDE_APPLE_AUD", "")
STORE: auth.AccountStore | None = None  # main() 里初始化


def demo_token_ok(header_value: str | None) -> bool:
    """请求头里的访问口令是否是演示口令。用 hmac 比较避免时序侧信道。"""
    if not DEMO_TOKEN or not header_value:
        return False
    return hmac.compare_digest(header_value, DEMO_TOKEN)


def _to_float(value, default=None):
    """把 JSON 里的数字字段转成 float，转不了时返回 default。"""
    if value is None or isinstance(value, bool):
        return default
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def authenticate(header_value: str | None) -> tuple[dict, int | None] | None:
    """X-API-Key 鉴权，返回 (账号, 会话到期时间)。demo 账号到期时间为 None。"""
    if not header_value:
        return None
    if demo_token_ok(header_value):
        return auth.demo_account(), None
    if STORE is not None:
        return STORE.validate_session(header_value)
    return None


class Handler(BaseHTTPRequestHandler):
    server_version = "WealthAide/1.0"
    protocol_version = "HTTP/1.1"

    # ------------------------------------------------------------ 工具

    def _send_json(self, status: int, payload: dict, extra_headers: dict | None = None) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        for name, value in (extra_headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def _send_error(self, status: int, code: str, message: str) -> None:
        self._send_json(status, {"error": {"code": code, "message": message}})

    def _read_json_body(self) -> dict | None:
        try:
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length))
            return body if isinstance(body, dict) else None
        except (ValueError, json.JSONDecodeError):
            return None

    def log_message(self, fmt: str, *args) -> None:  # 交给 logging，便于 journald 收集
        log.info("%s %s", self.address_string(), fmt % args)

    # ------------------------------------------------------------ 路由

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/")
        params = urllib.parse.parse_qs(parsed.query)

        if path == "/healthz":
            self._send_json(200, {"ok": True})
            return

        auth_result = authenticate(self.headers.get("X-API-Key"))
        if auth_result is None:
            self._send_error(401, "unauthorized", "访问口令不正确或登录已过期，请重新登录")
            return
        account, expires_at = auth_result
        extra_headers = {"X-Token-Expires": str(expires_at)} if expires_at else None

        if path == "/api/v1/auth/me":
            payload = {"account": account}
            if expires_at:
                payload["expiresAt"] = expires_at
            self._send_json(200, payload, extra_headers)
        elif path == "/api/v1/search":
            self._handle_search(params, extra_headers)
        elif path == "/api/v1/quote":
            self._handle_quote(params, extra_headers)
        elif path == "/api/v1/quotes":
            self._handle_quotes(params, extra_headers)
        elif path == "/api/v1/watchlist":
            self._handle_get_watchlist(account, extra_headers)
        elif path == "/api/v1/trades":
            self._handle_get_trades(account, extra_headers)
        elif path == "/api/v1/portfolios":
            self._handle_get_portfolios(account, extra_headers)
        elif path == "/api/v1/holding-order":
            self._handle_get_holding_order(account, extra_headers)
        elif path == "/api/v1/manual-prices":
            self._handle_get_manual_prices(account, extra_headers)
        elif path == "/api/v1/fx":
            self._handle_fx(extra_headers)
        elif path == "/api/v1/dividends":
            self._handle_dividends(params, extra_headers)
        elif path == "/api/v1/history":
            self._handle_history(params, extra_headers)
        else:
            self._send_error(404, "not_found", "没有这个接口")

    def do_PUT(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/")

        if path not in ("/api/v1/watchlist", "/api/v1/trades", "/api/v1/portfolios",
                        "/api/v1/holding-order", "/api/v1/manual-prices"):
            self._send_error(404, "not_found", "没有这个接口")
            return

        auth_result = authenticate(self.headers.get("X-API-Key"))
        if auth_result is None:
            self._send_error(401, "unauthorized", "访问口令不正确或登录已过期，请重新登录")
            return
        account, expires_at = auth_result
        extra_headers = {"X-Token-Expires": str(expires_at)} if expires_at else None
        if path == "/api/v1/watchlist":
            self._handle_put_watchlist(account, extra_headers)
        elif path == "/api/v1/trades":
            self._handle_put_trades(account, extra_headers)
        elif path == "/api/v1/portfolios":
            self._handle_put_portfolios(account, extra_headers)
        elif path == "/api/v1/holding-order":
            self._handle_put_holding_order(account, extra_headers)
        else:
            self._handle_put_manual_prices(account, extra_headers)

    def do_POST(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/")

        if path == "/api/v1/auth/apple":
            self._handle_apple_login()
            return
        if path == "/api/v1/auth/logout":
            token = self.headers.get("X-API-Key")
            if token and not demo_token_ok(token) and STORE is not None:
                STORE.revoke_session(token)
            self._send_json(200, {"ok": True})
            return
        self._send_error(404, "not_found", "没有这个接口")

    # ------------------------------------------------------------ 登录

    def _handle_apple_login(self) -> None:
        body = self._read_json_body()
        identity_token = (body or {}).get("identityToken", "")
        if not identity_token or not isinstance(identity_token, str):
            self._send_error(400, "bad_request", "缺少 identityToken")
            return
        if STORE is None or not APPLE_AUD:
            self._send_error(503, "unavailable", "服务端未配置 Apple 登录")
            return
        try:
            claims = auth.verify_apple_identity_token(identity_token, APPLE_AUD)
        except auth.AuthError as exc:
            self._send_error(401, "unauthorized", f"Apple 登录校验失败：{exc}")
            return
        except Exception as exc:  # 拉 Apple 公钥失败等
            log.warning("apple login upstream error: %s", exc)
            self._send_error(502, "upstream_error", "暂时无法验证 Apple 登录，请稍后再试")
            return

        name = body.get("name")
        account = STORE.find_or_create_account(claims["sub"], name if isinstance(name, str) else None)
        token, expires_at = STORE.issue_session(account["id"])
        log.info("apple login: account %s created session", account["id"])
        self._send_json(200, {
            "token": token,
            "expiresAt": expires_at,
            "account": {"id": account["id"], "name": account["name"], "type": "apple"},
        })

    # ------------------------------------------------------------ 接口

    def _handle_search(self, params: dict, extra_headers: dict | None = None) -> None:
        query = (params.get("q") or [""])[0].strip()
        if not query:
            self._send_error(400, "bad_request", "缺少查询关键词 q")
            return
        cached = SEARCH_CACHE.get(query)
        if cached is not None:
            self._send_json(200, {"items": cached}, extra_headers)
            return
        try:
            items = sources.search(query)
        except sources.UpstreamError as exc:
            log.warning("search %r upstream error: %s", query, exc)
            self._send_error(502, "upstream_error", "行情数据源暂时不可用，请稍后再试")
            return
        SEARCH_CACHE.put(query, items)
        self._send_json(200, {"items": items}, extra_headers)

    def _handle_quote(self, params: dict, extra_headers: dict | None = None) -> None:
        security_id = (params.get("id") or [""])[0].strip().upper()
        if not security_id:
            self._send_error(400, "bad_request", "缺少标的 id")
            return
        try:
            quote = self._quote_cached(security_id)
        except ValueError:
            self._send_error(400, "bad_request", "标的 id 格式不对，应为 市场.代码，如 SH.600519")
            return
        except sources.NotFound:
            self._send_error(404, "not_found", "没有找到这个标的")
            return
        except sources.UpstreamError as exc:
            log.warning("quote %s upstream error: %s", security_id, exc)
            self._send_error(502, "upstream_error", "行情数据源暂时不可用，请稍后再试")
            return
        self._send_json(200, {"quote": quote}, extra_headers)

    def _handle_quotes(self, params: dict, extra_headers: dict | None = None) -> None:
        raw = (params.get("ids") or [""])[0]
        security_ids = [s.strip().upper() for s in raw.split(",") if s.strip()]
        if not security_ids:
            self._send_error(400, "bad_request", "缺少标的 ids")
            return
        if len(security_ids) > MAX_QUOTES_PER_REQUEST:
            self._send_error(400, "bad_request", f"一次最多查询 {MAX_QUOTES_PER_REQUEST} 个标的")
            return
        try:
            for security_id in security_ids:
                sources.split_id(security_id)
        except ValueError:
            self._send_error(400, "bad_request", "标的 id 格式不对，应为 市场.代码，如 SH.600519")
            return

        result: dict[str, dict] = {}
        missing: list[str] = []
        for security_id in security_ids:
            cached = QUOTE_CACHE.get(security_id)
            if cached is not None:
                result[security_id] = cached
            else:
                missing.append(security_id)
        if missing:
            try:
                fetched = sources.get_quotes(missing)
            except sources.UpstreamError as exc:
                log.warning("quotes upstream error: %s", exc)
                fetched = {}
            fresh = {sid: quote for sid, quote in fetched.items() if quote is not None}
            if fresh:
                # 先并行拉一遍分红事件填充缓存，逐个标记时就是缓存命中，
                # 否则除息标记会串行请求上游，拖慢整个批量报价。
                dividends.get_dividends(list(fresh.keys()))
            for security_id, quote in fresh.items():
                dividends.mark_ex_dividend(quote)
                QUOTE_CACHE.put(security_id, quote)
                result[security_id] = quote
        self._send_json(200, {"quotes": result}, extra_headers)

    def _handle_get_watchlist(self, account: dict, extra_headers: dict | None = None) -> None:
        items = STORE.get_watchlist(account["id"])
        self._send_json(200, {"items": items}, extra_headers)

    def _handle_put_watchlist(self, account: dict, extra_headers: dict | None = None) -> None:
        body = self._read_json_body()
        items = (body or {}).get("items")
        if not isinstance(items, list):
            self._send_error(400, "bad_request", "请求体应为 {\"items\": [...]}")
            return
        if len(items) > MAX_WATCHLIST_ITEMS:
            self._send_error(400, "bad_request", f"关注列表最多 {MAX_WATCHLIST_ITEMS} 条")
            return

        cleaned: list[dict] = []
        seen: set[str] = set()
        for raw in items:
            if not isinstance(raw, dict):
                self._send_error(400, "bad_request", "关注列表条目格式不对")
                return
            security_id = str(raw.get("id") or "").strip().upper()
            try:
                sources.split_id(security_id)
            except ValueError:
                self._send_error(400, "bad_request", f"标的 id 格式不对：{security_id}")
                return
            if security_id in seen:
                continue
            seen.add(security_id)
            cleaned.append({
                "id": security_id,
                "name": str(raw.get("name") or "")[:MAX_NAME_LENGTH],
                "typeName": str(raw.get("typeName") or "")[:MAX_TYPE_NAME_LENGTH],
            })

        STORE.replace_watchlist(account["id"], cleaned)
        self._send_json(200, {"items": cleaned}, extra_headers)

    def _handle_get_trades(self, account: dict, extra_headers: dict | None = None) -> None:
        items = STORE.get_trades(account["id"])
        self._send_json(200, {"items": items}, extra_headers)

    def _handle_put_trades(self, account: dict, extra_headers: dict | None = None) -> None:
        body = self._read_json_body()
        items = (body or {}).get("items")
        if not isinstance(items, list):
            self._send_error(400, "bad_request", "请求体应为 {\"items\": [...]}")
            return
        if len(items) > MAX_TRADE_ITEMS:
            self._send_error(400, "bad_request", f"交易记录最多 {MAX_TRADE_ITEMS} 条")
            return

        cleaned: list[dict] = []
        seen: set[str] = set()
        for raw in items:
            if not isinstance(raw, dict):
                self._send_error(400, "bad_request", "交易记录格式不对")
                return
            record = self._clean_trade(raw)
            if record is None:
                return  # 校验失败时 _clean_trade 已经返回了错误响应
            if record["id"] in seen:
                continue
            seen.add(record["id"])
            cleaned.append(record)

        STORE.replace_trades(account["id"], cleaned)
        self._send_json(200, {"items": cleaned}, extra_headers)

    def _clean_trade(self, raw: dict) -> dict | None:
        """校验并规范化一条交易记录，不合法时返回 None（已写出错误响应）。"""
        record_id = str(raw.get("id") or "").strip()
        if not record_id or len(record_id) > MAX_RECORD_ID_LENGTH:
            self._send_error(400, "bad_request", "交易记录缺少 id 或 id 过长")
            return None
        side = str(raw.get("side") or "").strip()
        if side not in TRADE_SIDES:
            self._send_error(400, "bad_request", "side 只能是 buy、sell 或 dividend")
            return None
        security_id = str(raw.get("securityId") or "").strip()
        if not security_id or len(security_id) > MAX_SECURITY_ID_LENGTH:
            self._send_error(400, "bad_request", "缺少资产标的编码或编码过长")
            return None
        manual = bool(raw.get("manual"))
        if not manual:
            try:
                sources.split_id(security_id)
            except ValueError:
                self._send_error(400, "bad_request", f"标的 id 格式不对：{security_id}")
                return None
        currency = str(raw.get("currency") or "").strip().upper()
        if currency not in TRADE_CURRENCIES:
            self._send_error(400, "bad_request", "货币种类只支持 USD、HKD、CNY")
            return None
        category = str(raw.get("category") or "").strip()
        if category not in TRADE_CATEGORIES:
            self._send_error(400, "bad_request", "标的类别不在支持的范围里")
            return None
        quantity = _to_float(raw.get("quantity"))
        price = _to_float(raw.get("price"))
        fee = _to_float(raw.get("fee"), 0.0)
        if quantity is None or quantity < 0 or (side != "dividend" and quantity == 0):
            self._send_error(400, "bad_request", "数量必须大于 0")
            return None
        if price is None or price < 0 or (side == "dividend" and price == 0):
            self._send_error(400, "bad_request", "价格不能为负数")
            return None
        if fee is None or fee < 0:
            self._send_error(400, "bad_request", "手续费不能为负数")
            return None
        try:
            traded_at = int(raw.get("tradedAt"))
        except (TypeError, ValueError):
            self._send_error(400, "bad_request", "交易时间格式不对")
            return None
        if traded_at <= 0 or traded_at > MAX_TRADE_TIME:
            self._send_error(400, "bad_request", "交易时间超出范围")
            return None
        return {
            "id": record_id, "side": side, "securityId": security_id, "manual": manual,
            "name": str(raw.get("name") or "")[:MAX_NAME_LENGTH],
            "quantity": quantity, "price": price, "currency": currency, "fee": fee,
            "category": category, "tradedAt": traded_at,
        }

    # ------------------------------------------------------------ 投资组合

    def _handle_get_portfolios(self, account: dict, extra_headers: dict | None = None) -> None:
        items = STORE.get_portfolios(account["id"])
        self._send_json(200, {"items": items}, extra_headers)

    def _handle_put_portfolios(self, account: dict, extra_headers: dict | None = None) -> None:
        body = self._read_json_body()
        items = (body or {}).get("items")
        if not isinstance(items, list):
            self._send_error(400, "bad_request", "请求体应为 {\"items\": [...]}")
            return
        if len(items) > MAX_PORTFOLIOS:
            self._send_error(400, "bad_request", f"投资组合最多 {MAX_PORTFOLIOS} 个")
            return

        cleaned: list[dict] = []
        seen: set[str] = set()
        for raw in items:
            if not isinstance(raw, dict):
                self._send_error(400, "bad_request", "投资组合格式不对")
                return
            record = self._clean_portfolio(raw)
            if record is None:
                return  # 校验失败时 _clean_portfolio 已经返回了错误响应
            if record["id"] in seen:
                continue
            seen.add(record["id"])
            cleaned.append(record)

        STORE.replace_portfolios(account["id"], cleaned)
        self._send_json(200, {"items": cleaned}, extra_headers)

    def _clean_portfolio(self, raw: dict) -> dict | None:
        """校验并规范化一个投资组合，不合法时返回 None（已写出错误响应）。"""
        portfolio_id = str(raw.get("id") or "").strip()
        if not portfolio_id or len(portfolio_id) > MAX_RECORD_ID_LENGTH:
            self._send_error(400, "bad_request", "投资组合缺少 id 或 id 过长")
            return None
        name = str(raw.get("name") or "").strip()[:MAX_NAME_LENGTH]
        if not name:
            self._send_error(400, "bad_request", "投资组合需要名称")
            return None
        security_ids = raw.get("securityIds")
        if not isinstance(security_ids, list) or len(security_ids) > MAX_PORTFOLIO_MEMBERS:
            self._send_error(400, "bad_request", f"组合内资产最多 {MAX_PORTFOLIO_MEMBERS} 个")
            return None
        members: list[str] = []
        member_seen: set[str] = set()
        for value in security_ids:
            security_id = str(value or "").strip()
            if not security_id or len(security_id) > MAX_SECURITY_ID_LENGTH:
                self._send_error(400, "bad_request", "组合里的资产编码格式不对")
                return None
            if security_id not in member_seen:
                member_seen.add(security_id)
                members.append(security_id)

        raw_thresholds = raw.get("thresholds")
        if raw_thresholds is None:
            raw_thresholds = {}
        if not isinstance(raw_thresholds, dict):
            self._send_error(400, "bad_request", "thresholds 格式不对")
            return None
        thresholds: dict[str, dict] = {}
        for category, limits in raw_thresholds.items():
            category = str(category)
            if category not in TRADE_CATEGORIES or not isinstance(limits, dict):
                self._send_error(400, "bad_request", "thresholds 里的类别不对")
                return None
            threshold = {}
            for key in ("min", "max"):
                value = _to_float(limits.get(key))
                if value is not None:
                    if value < 0 or value > MAX_THRESHOLD_PERCENT:
                        self._send_error(400, "bad_request", f"阈值要在 0-{MAX_THRESHOLD_PERCENT} 之间")
                        return None
                    threshold[key] = value
            low = threshold.get("min")
            high = threshold.get("max")
            if low is not None and high is not None and low > high:
                self._send_error(400, "bad_request", "下限不能高于上限")
                return None
            thresholds[category] = threshold

        return {"id": portfolio_id, "name": name, "securityIds": members, "thresholds": thresholds}

    # ------------------------------------------------------------ 持仓排序

    def _handle_get_holding_order(self, account: dict, extra_headers: dict | None = None) -> None:
        items = STORE.get_holding_order(account["id"])
        self._send_json(200, {"items": items}, extra_headers)

    def _handle_put_holding_order(self, account: dict, extra_headers: dict | None = None) -> None:
        body = self._read_json_body()
        items = (body or {}).get("items")
        if not isinstance(items, list):
            self._send_error(400, "bad_request", "请求体应为 {\"items\": [...]}")
            return
        if len(items) > MAX_HOLDING_ORDER_ITEMS:
            self._send_error(400, "bad_request", f"持仓排序最多 {MAX_HOLDING_ORDER_ITEMS} 条")
            return

        # 标的可能是不符合「市场.代码」格式的手动标的，这里只校验非空和长度
        cleaned: list[str] = []
        seen: set[str] = set()
        for raw in items:
            security_id = str(raw or "").strip()
            if not security_id or len(security_id) > MAX_SECURITY_ID_LENGTH:
                self._send_error(400, "bad_request", "持仓排序里的标的编码格式不对")
                return
            if security_id not in seen:
                seen.add(security_id)
                cleaned.append(security_id)

        STORE.replace_holding_order(account["id"], cleaned)
        self._send_json(200, {"items": cleaned}, extra_headers)

    # ------------------------------------------------------------ 手动标的价格记录

    def _handle_get_manual_prices(self, account: dict, extra_headers: dict | None = None) -> None:
        items = STORE.get_manual_prices(account["id"])
        self._send_json(200, {"items": items}, extra_headers)

    def _handle_put_manual_prices(self, account: dict, extra_headers: dict | None = None) -> None:
        body = self._read_json_body()
        items = (body or {}).get("items")
        if not isinstance(items, list):
            self._send_error(400, "bad_request", "请求体应为 {\"items\": [...]}")
            return
        if len(items) > MAX_MANUAL_PRICE_ITEMS:
            self._send_error(400, "bad_request", f"价格记录最多 {MAX_MANUAL_PRICE_ITEMS} 条")
            return

        # 手动标的可能不符合「市场.代码」格式，securityId 只校验非空和长度
        records: dict[tuple[str, str], dict] = {}
        for raw in items:
            if not isinstance(raw, dict):
                self._send_error(400, "bad_request", "价格记录格式不对")
                return
            security_id = str(raw.get("securityId") or "").strip()
            if not security_id or len(security_id) > MAX_SECURITY_ID_LENGTH:
                self._send_error(400, "bad_request", "价格记录里的标的编码格式不对")
                return
            date = str(raw.get("date") or "").strip()
            if not _valid_price_date(date):
                self._send_error(400, "bad_request", f"价格记录日期格式不对：{date}")
                return
            price = _to_float(raw.get("price"))
            if price is None or price < 0:
                self._send_error(400, "bad_request", "价格不能为负数")
                return
            # 同一标的同一日期去重，保留最后一条
            records[(security_id, date)] = {
                "securityId": security_id, "date": date, "price": price,
            }

        cleaned = list(records.values())
        STORE.replace_manual_prices(account["id"], cleaned)
        self._send_json(200, {"items": cleaned}, extra_headers)

    # ------------------------------------------------------------ 历史价格

    def _handle_history(self, params: dict, extra_headers: dict | None = None) -> None:
        security_id = (params.get("id") or [""])[0].strip().upper()
        granularity = (params.get("granularity") or ["day"])[0].strip().lower()
        if granularity not in ("day", "month"):
            self._send_error(400, "bad_request", "granularity 只能是 day 或 month")
            return
        try:
            sources.split_id(security_id)
        except ValueError:
            self._send_error(400, "bad_request", "标的 id 格式不对，应为 市场.代码，如 SH.600519")
            return
        cache_key = f"{security_id}:{granularity}"
        cached = HISTORY_CACHE.get(cache_key)
        if cached is not None:
            self._send_json(200, cached, extra_headers)
            return
        try:
            points = sources.get_history(security_id, granularity)
        except sources.UpstreamError as exc:
            log.warning("history %s upstream error: %s", security_id, exc)
            self._send_error(502, "upstream_error", "历史价格数据源暂时不可用，请稍后再试")
            return
        payload = {"id": security_id, "granularity": granularity, "points": points}
        HISTORY_CACHE.put(cache_key, payload)
        self._send_json(200, payload, extra_headers)

    def _handle_dividends(self, params: dict, extra_headers: dict | None = None) -> None:
        raw = (params.get("ids") or [""])[0]
        security_ids = [s.strip().upper() for s in raw.split(",") if s.strip()]
        if not security_ids:
            self._send_error(400, "bad_request", "缺少标的 ids")
            return
        if len(security_ids) > MAX_QUOTES_PER_REQUEST:
            self._send_error(400, "bad_request", f"一次最多查询 {MAX_QUOTES_PER_REQUEST} 个标的")
            return
        try:
            for security_id in security_ids:
                sources.split_id(security_id)
        except ValueError:
            self._send_error(400, "bad_request", "标的 id 格式不对，应为 市场.代码，如 SH.600519")
            return
        self._send_json(200, {"dividends": dividends.get_dividends(security_ids)}, extra_headers)

    def _handle_fx(self, extra_headers: dict | None = None) -> None:
        cached = FX_CACHE.get("fx")
        if cached is not None:
            self._send_json(200, cached, extra_headers)
            return
        try:
            rates = sources.get_fx_rates()
        except sources.UpstreamError as exc:
            log.warning("fx upstream error: %s", exc)
            self._send_error(502, "upstream_error", "汇率数据源暂时不可用，请稍后再试")
            return
        FX_CACHE.put("fx", rates)
        self._send_json(200, rates, extra_headers)

    def _quote_cached(self, security_id: str) -> dict:
        cached = QUOTE_CACHE.get(security_id)
        if cached is not None:
            return cached
        quote = sources.get_quote(security_id)
        dividends.mark_ex_dividend(quote)
        QUOTE_CACHE.put(security_id, quote)
        return quote


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    if not DEMO_TOKEN:
        raise SystemExit("WEALTHAIDE_DEMO_TOKEN 未配置")
    if not APPLE_AUD:
        raise SystemExit("WEALTHAIDE_APPLE_AUD 未配置（App 的 Bundle ID）")
    global STORE
    STORE = auth.AccountStore(auth.default_db_path())
    host = os.environ.get("WEALTHAIDE_HOST", "127.0.0.1")
    port = int(os.environ.get("WEALTHAIDE_PORT", "8700"))
    server = ThreadingHTTPServer((host, port), Handler)
    log.info("listening on %s:%d", host, port)
    server.serve_forever()


if __name__ == "__main__":
    main()
