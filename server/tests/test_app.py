"""app 接口测试：起一个真实 HTTP 服务（临时 sqlite 库、演示口令），
行情和分红的上游请求全部 monkeypatch 掉，不访问外部服务。"""
import json
import threading
import urllib.request
from http.server import ThreadingHTTPServer

import pytest

import app
import auth
import dividends


@pytest.fixture()
def server(monkeypatch, tmp_path):
    """启动一个监听随机端口的测试服务，返回 (base_url, 请求头)。"""
    monkeypatch.setattr(app, "DEMO_TOKEN", "test-token")
    monkeypatch.setattr(app, "STORE", auth.AccountStore(str(tmp_path / "accounts.db")))
    # 行情/搜索/汇率/历史缓存是模块级的，清空避免用例之间串数据
    app.QUOTE_CACHE._data.clear()
    app.SEARCH_CACHE._data.clear()
    app.FX_CACHE._data.clear()
    app.HISTORY_CACHE._data.clear()
    httpd = ThreadingHTTPServer(("127.0.0.1", 0), app.Handler)
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{httpd.server_address[1]}", {"X-API-Key": "test-token"}
    httpd.shutdown()
    thread.join()


def _request(base, method, path, headers=None, payload=None):
    body = json.dumps(payload).encode() if payload is not None else None
    request = urllib.request.Request(base + path, data=body, method=method, headers=headers or {})
    if body is not None:
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            return response.status, json.loads(response.read())
    except urllib.error.HTTPError as error:
        return error.code, json.loads(error.read())


def _trade(**overrides):
    record = {"id": "r1", "side": "buy", "securityId": "SH.600519", "manual": False,
              "name": "贵州茅台", "quantity": 100, "price": 1465.5, "currency": "CNY",
              "fee": 0, "category": "稳健股票", "tradedAt": 1780315200}
    record.update(overrides)
    return record


# ---------------------------------------------------------------- 鉴权与健康检查


def test_healthz_no_auth(server):
    status, body = _request(server[0], "GET", "/healthz")
    assert status == 200 and body["ok"] is True


def test_unauthorized(server):
    status, body = _request(server[0], "GET", "/api/v1/trades")
    assert status == 401
    assert body["error"]["code"] == "unauthorized"


def test_auth_me_with_demo_token(server):
    status, body = _request(server[0], "GET", "/api/v1/auth/me", server[1])
    assert status == 200
    assert body["account"]["id"] == "demo"


# ---------------------------------------------------------------- 分红接口


def test_dividends_requires_ids(server):
    status, body = _request(server[0], "GET", "/api/v1/dividends", server[1])
    assert status == 400 and "ids" in body["error"]["message"]


def test_dividends_rejects_bad_id(server):
    status, body = _request(server[0], "GET", "/api/v1/dividends?ids=600519", server[1])
    assert status == 400


def test_dividends_rejects_too_many(server):
    ids = ",".join(f"SH.{600000 + i}" for i in range(101))
    status, _ = _request(server[0], "GET", f"/api/v1/dividends?ids={ids}", server[1])
    assert status == 400


def test_dividends_ok(server, monkeypatch):
    events = [{"date": "2026-06-26", "amount": 28.0242, "currency": "CNY"}]
    monkeypatch.setattr(dividends, "get_dividends", lambda ids: {"SH.600519": events})
    status, body = _request(server[0], "GET", "/api/v1/dividends?ids=SH.600519", server[1])
    assert status == 200
    assert body["dividends"]["SH.600519"] == events


# ---------------------------------------------------------------- 报价的除息标记


def test_quote_marks_ex_dividend(server, monkeypatch):
    """港股除息日当天的报价应带上 exDividend。"""
    quote = {"id": "HK.00700", "code": "00700", "name": "腾讯控股", "market": "HK",
             "currency": "HKD", "priceType": "realtime", "price": 350.0, "prevClose": 355.0,
             "exDividend": None, "change": -5.0, "changePercent": -1.4, "open": 351.0,
             "high": 352.0, "low": 349.0, "time": None, "date": None, "accNav": None,
             "yieldPer10k": None, "sevenDayYield": None, "source": "test"}
    monkeypatch.setattr(app.sources, "get_quote", lambda sid: dict(quote))
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-05-15", "amount": 5.3, "currency": "HKD"}])
    # 报价时间设成除息日当天（中国时间 2026-05-15 12:00 = UTC 04:00）
    import datetime
    quote["time"] = int(datetime.datetime(2026, 5, 15, 4, 0,
                                          tzinfo=datetime.timezone.utc).timestamp())
    status, body = _request(server[0], "GET", "/api/v1/quote?id=HK.00700", server[1])
    assert status == 200
    assert body["quote"]["exDividend"] == 5.3


def test_quote_a_share_never_marks(server, monkeypatch):
    """A 股昨收已由交易所扣除分红，报价不带 exDividend。"""
    quote = {"id": "SH.600519", "code": "600519", "name": "贵州茅台", "market": "SH",
             "currency": "CNY", "priceType": "realtime", "price": 1481.0, "prevClose": 1465.5,
             "exDividend": None, "change": 15.5, "changePercent": 1.06, "open": 1470.0,
             "high": 1485.0, "low": 1466.0, "time": None, "date": None, "accNav": None,
             "yieldPer10k": None, "sevenDayYield": None, "source": "test"}
    monkeypatch.setattr(app.sources, "get_quote", lambda sid: dict(quote))
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-06-26", "amount": 28.0, "currency": "CNY"}])
    import datetime
    quote["time"] = int(datetime.datetime(2026, 6, 26, 4, 0,
                                          tzinfo=datetime.timezone.utc).timestamp())
    status, body = _request(server[0], "GET", "/api/v1/quote?id=SH.600519", server[1])
    assert status == 200
    assert body["quote"]["exDividend"] is None


# ---------------------------------------------------------------- 交易记录


def test_trades_put_get_roundtrip(server):
    status, _ = _request(server[0], "PUT", "/api/v1/trades", server[1],
                         {"items": [_trade(), _trade(id="r2", side="sell", quantity=10,
                                                     tradedAt=1780401600)]})
    assert status == 200
    status, body = _request(server[0], "GET", "/api/v1/trades", server[1])
    assert status == 200
    # 按交易时间从近到远返回
    assert [t["id"] for t in body["items"]] == ["r2", "r1"]
    assert body["items"][1]["name"] == "贵州茅台"


def test_trades_rejects_bare_array(server):
    status, body = _request(server[0], "PUT", "/api/v1/trades", server[1], [_trade()])
    assert status == 400


def test_trades_dedupes_by_id(server):
    status, body = _request(server[0], "PUT", "/api/v1/trades", server[1],
                            {"items": [_trade(), _trade()]})
    assert status == 200
    assert len(body["items"]) == 1


@pytest.mark.parametrize("override", [
    {"side": "hold"},                    # 方向不合法
    {"securityId": "600519"},            # 线上标的 id 格式不对
    {"currency": "EUR"},                 # 货币不支持
    {"category": "期货"},                 # 类别不支持
    {"quantity": 0},                     # 数量必须大于 0
    {"quantity": -1},                    # 数量不能为负
    {"side": "dividend", "quantity": 0, "price": 0},   # 分红金额必须大于 0
    {"side": "dividend", "quantity": -1, "price": 100},  # 分红数量不能为负
    {"price": -1},                       # 价格不能为负
    {"fee": -0.1},                       # 手续费不能为负
    {"tradedAt": 0},                     # 时间必须大于 0
    {"tradedAt": "昨天"},                 # 时间必须是数字
])
def test_trades_validation(server, override):
    status, body = _request(server[0], "PUT", "/api/v1/trades", server[1],
                            {"items": [_trade(**override)]})
    assert status == 400
    assert body["error"]["code"] == "bad_request"


def test_trades_dividend_side(server):
    """手动录入的分红：side=dividend，数量为 0、price 是分红金额，合法落库。"""
    status, body = _request(server[0], "PUT", "/api/v1/trades", server[1],
                            {"items": [_trade(side="dividend", quantity=0, price=31275,
                                              securityId="HK.03416", currency="HKD")]})
    assert status == 200
    item = body["items"][0]
    assert item["side"] == "dividend"
    assert item["quantity"] == 0
    assert item["price"] == 31275


def test_trades_manual_security_id_not_validated(server):
    """手动标的的 securityId 是用户原始输入，不校验格式。"""
    status, body = _request(server[0], "PUT", "/api/v1/trades", server[1],
                            {"items": [_trade(securityId="某私募基金A", manual=True)]})
    assert status == 200
    assert body["items"][0]["securityId"] == "某私募基金A"


# ---------------------------------------------------------------- 关注列表


def test_watchlist_roundtrip(server):
    items = [{"id": "SH.600519", "name": "贵州茅台", "typeName": "沪A"},
             {"id": "US.AAPL", "name": "苹果", "typeName": "美股"}]
    status, _ = _request(server[0], "PUT", "/api/v1/watchlist", server[1], {"items": items})
    assert status == 200
    status, body = _request(server[0], "GET", "/api/v1/watchlist", server[1])
    assert status == 200
    assert [i["id"] for i in body["items"]] == ["SH.600519", "US.AAPL"]


def test_watchlist_rejects_bare_array(server):
    status, _ = _request(server[0], "PUT", "/api/v1/watchlist", server[1], [])
    assert status == 400


def test_watchlist_rejects_bad_id(server):
    status, _ = _request(server[0], "PUT", "/api/v1/watchlist", server[1],
                         {"items": [{"id": "600519", "name": "x", "typeName": "y"}]})
    assert status == 400


def test_watchlist_dedupes_and_uppercases(server):
    status, body = _request(server[0], "PUT", "/api/v1/watchlist", server[1],
                            {"items": [{"id": "sh.600519", "name": "a", "typeName": "b"},
                                       {"id": "SH.600519", "name": "c", "typeName": "d"}]})
    assert status == 200
    assert [i["id"] for i in body["items"]] == ["SH.600519"]


# ---------------------------------------------------------------- 投资组合


def _portfolio(**overrides):
    record = {"id": "p1", "name": "稳健组合", "securityIds": ["SH.600519", "某私募基金A"],
              "thresholds": {"稳健股票": {"min": 20, "max": 60}, "私募": {"min": None, "max": 30}}}
    record.update(overrides)
    return record


def test_portfolios_put_get_roundtrip(server):
    status, body = _request(server[0], "PUT", "/api/v1/portfolios", server[1],
                            {"items": [_portfolio(), _portfolio(id="p2", name="进取组合")]})
    assert status == 200
    status, body = _request(server[0], "GET", "/api/v1/portfolios", server[1])
    assert status == 200
    assert [p["id"] for p in body["items"]] == ["p1", "p2"]
    assert body["items"][0]["name"] == "稳健组合"
    assert body["items"][0]["securityIds"] == ["SH.600519", "某私募基金A"]
    assert body["items"][0]["thresholds"] == {
        "稳健股票": {"min": 20.0, "max": 60.0}, "私募": {"max": 30.0}}


def test_portfolios_rejects_bare_array(server):
    status, _ = _request(server[0], "PUT", "/api/v1/portfolios", server[1], [_portfolio()])
    assert status == 400


def test_portfolios_dedupes_members_and_ids(server):
    status, body = _request(server[0], "PUT", "/api/v1/portfolios", server[1],
                            {"items": [_portfolio(securityIds=["SH.600519", "SH.600519"]),
                                       _portfolio()]})
    assert status == 200
    assert len(body["items"]) == 1
    assert body["items"][0]["securityIds"] == ["SH.600519"]


@pytest.mark.parametrize("override", [
    {"name": ""},                                        # 名称不能为空
    {"securityIds": ["SH.600519"] * 201},                # 成员超过上限
    {"securityIds": [""]},                               # 成员编码为空
    {"thresholds": {"期货": {"min": 10}}},                # 类别不支持
    {"thresholds": {"稳健股票": {"min": 120}}},           # 阈值超上限
    {"thresholds": {"稳健股票": {"min": -1}}},            # 阈值不能为负
    {"thresholds": {"稳健股票": {"min": 60, "max": 20}}},  # 下限高于上限
    {"thresholds": ["稳健股票"]},                          # thresholds 必须是字典
])
def test_portfolios_validation(server, override):
    status, body = _request(server[0], "PUT", "/api/v1/portfolios", server[1],
                            {"items": [_portfolio(**override)]})
    assert status == 400
    assert body["error"]["code"] == "bad_request"


def test_portfolios_only_threshold(server):
    """只设下限或只设上限都是合法的。"""
    status, body = _request(server[0], "PUT", "/api/v1/portfolios", server[1],
                            {"items": [_portfolio(thresholds={"黄金": {"min": 5}})]})
    assert status == 200
    assert body["items"][0]["thresholds"] == {"黄金": {"min": 5}}


def test_portfolios_accounts_are_isolated(server):
    """不同账号的投资组合互相不可见。"""
    account = app.STORE.find_or_create_account("apple-sub-2", "用户二")
    token, _ = app.STORE.issue_session(account["id"])
    apple_headers = {"X-API-Key": token}
    status, _ = _request(server[0], "PUT", "/api/v1/portfolios", apple_headers,
                         {"items": [_portfolio()]})
    assert status == 200
    status, body = _request(server[0], "GET", "/api/v1/portfolios", server[1])
    assert body["items"] == []
    status, body = _request(server[0], "GET", "/api/v1/portfolios", apple_headers)
    assert len(body["items"]) == 1


# ---------------------------------------------------------------- 持仓排序


def test_holding_order_roundtrip(server):
    items = ["US.AAPL", "SH.600519", "某私募基金A"]
    status, body = _request(server[0], "PUT", "/api/v1/holding-order", server[1],
                            {"items": items})
    assert status == 200 and body["items"] == items
    status, body = _request(server[0], "GET", "/api/v1/holding-order", server[1])
    assert status == 200 and body["items"] == items


def test_holding_order_rejects_bare_array(server):
    status, _ = _request(server[0], "PUT", "/api/v1/holding-order", server[1], ["SH.600519"])
    assert status == 400


def test_holding_order_dedupes(server):
    status, body = _request(server[0], "PUT", "/api/v1/holding-order", server[1],
                            {"items": ["SH.600519", "US.AAPL", "SH.600519"]})
    assert status == 200 and body["items"] == ["SH.600519", "US.AAPL"]


@pytest.mark.parametrize("items", [
    [""],                    # 编码不能为空
    ["x" * 65],              # 编码过长
    ["SH.600519"] * 1001,    # 超过上限
])
def test_holding_order_validation(server, items):
    status, body = _request(server[0], "PUT", "/api/v1/holding-order", server[1],
                            {"items": items})
    assert status == 400
    assert body["error"]["code"] == "bad_request"


def test_holding_order_accounts_are_isolated(server):
    """不同账号的持仓排序互相不可见。"""
    account = app.STORE.find_or_create_account("apple-sub-3", "用户三")
    token, _ = app.STORE.issue_session(account["id"])
    apple_headers = {"X-API-Key": token}
    status, _ = _request(server[0], "PUT", "/api/v1/holding-order", apple_headers,
                         {"items": ["SH.600519"]})
    assert status == 200
    status, body = _request(server[0], "GET", "/api/v1/holding-order", server[1])
    assert body["items"] == []
    status, body = _request(server[0], "GET", "/api/v1/holding-order", apple_headers)
    assert body["items"] == ["SH.600519"]


# ---------------------------------------------------------------- 手动标的价格记录


def test_manual_prices_roundtrip(server):
    items = [
        {"securityId": "某私募基金A", "date": "2026-06-01", "price": 1.05},
        {"securityId": "某私募基金A", "date": "2026-09-01", "price": 1.12},
        {"securityId": "某私募基金B", "date": "2026-01-15", "price": 9800},
    ]
    status, body = _request(server[0], "PUT", "/api/v1/manual-prices", server[1],
                            {"items": items})
    assert status == 200
    status, body = _request(server[0], "GET", "/api/v1/manual-prices", server[1])
    assert status == 200
    assert body["items"] == [
        {"securityId": "某私募基金A", "date": "2026-06-01", "price": 1.05},
        {"securityId": "某私募基金A", "date": "2026-09-01", "price": 1.12},
        {"securityId": "某私募基金B", "date": "2026-01-15", "price": 9800},
    ]


def test_manual_prices_dedupes_same_date(server):
    """同一标的同一日期只保留最后一条。"""
    items = [
        {"securityId": "某私募基金A", "date": "2026-06-01", "price": 1.05},
        {"securityId": "某私募基金A", "date": "2026-06-01", "price": 1.20},
    ]
    status, body = _request(server[0], "PUT", "/api/v1/manual-prices", server[1],
                            {"items": items})
    assert status == 200 and body["items"] == [
        {"securityId": "某私募基金A", "date": "2026-06-01", "price": 1.20},
    ]


def test_manual_prices_rejects_bare_array(server):
    status, _ = _request(server[0], "PUT", "/api/v1/manual-prices", server[1],
                         [{"securityId": "A", "date": "2026-01-01", "price": 1}])
    assert status == 400


@pytest.mark.parametrize("record", [
    {"securityId": "", "date": "2026-01-01", "price": 1},             # 编码不能为空
    {"securityId": "x" * 65, "date": "2026-01-01", "price": 1},       # 编码过长
    {"securityId": "A", "date": "2026-13-01", "price": 1},            # 月份非法
    {"securityId": "A", "date": "2026-02-30", "price": 1},            # 日期不存在
    {"securityId": "A", "date": "2026/01/01", "price": 1},            # 格式不对
    {"securityId": "A", "date": "2200-01-01", "price": 1},            # 超过上限
    {"securityId": "A", "date": "2026-01-01", "price": -1},           # 价格不能为负
    {"securityId": "A", "date": "2026-01-01", "price": "abc"},        # 价格不是数字
    {"securityId": "A", "date": "2026-01-01"},                        # 缺少价格
])
def test_manual_prices_validation(server, record):
    status, body = _request(server[0], "PUT", "/api/v1/manual-prices", server[1],
                            {"items": [record]})
    assert status == 400
    assert body["error"]["code"] == "bad_request"


def test_manual_prices_rejects_too_many(server):
    items = [{"securityId": "A", "date": f"2026-01-{(i % 28) + 1:02d}", "price": i + 1}
             for i in range(5001)]
    status, _ = _request(server[0], "PUT", "/api/v1/manual-prices", server[1], {"items": items})
    assert status == 400


def test_manual_prices_accounts_are_isolated(server):
    """不同账号的手动标的价格记录互相不可见。"""
    account = app.STORE.find_or_create_account("apple-sub-4", "用户四")
    token, _ = app.STORE.issue_session(account["id"])
    apple_headers = {"X-API-Key": token}
    status, _ = _request(server[0], "PUT", "/api/v1/manual-prices", apple_headers,
                         {"items": [{"securityId": "某私募基金A", "date": "2026-06-01",
                                     "price": 1.05}]})
    assert status == 200
    status, body = _request(server[0], "GET", "/api/v1/manual-prices", server[1])
    assert body["items"] == []
    status, body = _request(server[0], "GET", "/api/v1/manual-prices", apple_headers)
    assert body["items"] == [{"securityId": "某私募基金A", "date": "2026-06-01",
                              "price": 1.05}]


# ---------------------------------------------------------------- 历史价格


def test_history_rejects_bad_granularity(server):
    status, body = _request(server[0], "GET", "/api/v1/history?id=SH.600519&granularity=week", server[1])
    assert status == 400


def test_history_rejects_bad_id(server):
    status, body = _request(server[0], "GET", "/api/v1/history?id=600519", server[1])
    assert status == 400


def test_history_ok_and_cached(server, monkeypatch):
    points = [{"date": "2026-11-30", "close": 1465.5}, {"date": "2026-12-01", "close": 1481.06}]
    calls = []
    monkeypatch.setattr(app.sources, "get_history",
                        lambda sid, granularity: calls.append((sid, granularity)) or points)
    status, body = _request(server[0], "GET", "/api/v1/history?id=sh.600519&granularity=day", server[1])
    assert status == 200
    assert body["id"] == "SH.600519" and body["granularity"] == "day"
    assert body["points"] == points
    # 第二次请求走缓存，不再调数据源
    status, body = _request(server[0], "GET", "/api/v1/history?id=SH.600519&granularity=day", server[1])
    assert status == 200 and len(calls) == 1
    # 不同粒度分开缓存
    status, _ = _request(server[0], "GET", "/api/v1/history?id=SH.600519&granularity=month", server[1])
    assert status == 200 and len(calls) == 2


def test_history_upstream_error(server, monkeypatch):
    import sources
    monkeypatch.setattr(app.sources, "get_history",
                        lambda sid, g: (_ for _ in ()).throw(sources.UpstreamError("boom")))
    status, body = _request(server[0], "GET", "/api/v1/history?id=SH.600519", server[1])
    assert status == 502


# ---------------------------------------------------------------- 账号数据隔离


def test_accounts_are_isolated(server):
    """不同账号的交易记录互相不可见。"""
    account = app.STORE.find_or_create_account("apple-sub-1", "用户一")
    token, _ = app.STORE.issue_session(account["id"])
    apple_headers = {"X-API-Key": token}

    status, _ = _request(server[0], "PUT", "/api/v1/trades", apple_headers, {"items": [_trade()]})
    assert status == 200
    # demo 账号看不到 apple 账号的记录
    status, body = _request(server[0], "GET", "/api/v1/trades", server[1])
    assert body["items"] == []
    # apple 账号能看到自己的
    status, body = _request(server[0], "GET", "/api/v1/trades", apple_headers)
    assert len(body["items"]) == 1
