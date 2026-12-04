"""dividends 模块单元测试：四个市场的分红解析、除息标记、事件缓存。

全部用样本数据（fixture） monkeypatch 掉网络请求，不访问外部服务。
样本来自 2026-12-01 各上游接口/页面的真实返回，结构变化时这些测试会暴露问题。
"""
import pytest

import dividends
from sources import UpstreamError


@pytest.fixture(autouse=True)
def _clear_event_cache():
    """每个用例开始前清空分红缓存，避免互相污染。"""
    dividends._EVENT_CACHE.clear()
    dividends._globalx_slugs.clear()
    dividends._globalx_loaded = False
    yield
    dividends._EVENT_CACHE.clear()
    dividends._globalx_slugs.clear()
    dividends._globalx_loaded = False


# ---------------------------------------------------------------- A 股解析

A_SHARE_PAYLOAD = {
    "result": {"data": [
        # 贵州茅台 2025 年报分红：10 派 280.2423 元
        {"SECURITY_CODE": "600519", "EX_DIVIDEND_DATE": "2026-06-26 00:00:00",
         "PRETAX_BONUS_RMB": 280.2423, "ASSIGN_PROGRESS": "实施分配"},
        # 预案还没实施，不能算
        {"SECURITY_CODE": "600519", "EX_DIVIDEND_DATE": "2027-06-25 00:00:00",
         "PRETAX_BONUS_RMB": 100.0, "ASSIGN_PROGRESS": "预案"},
        # 只送转不派息：没有现金
        {"SECURITY_CODE": "600519", "EX_DIVIDEND_DATE": "2020-06-24 00:00:00",
         "PRETAX_BONUS_RMB": None, "ASSIGN_PROGRESS": "实施分配"},
        # 实施分配但没有除息日期
        {"SECURITY_CODE": "600519", "EX_DIVIDEND_DATE": None,
         "PRETAX_BONUS_RMB": 50.0, "ASSIGN_PROGRESS": "实施分配"},
    ]}
}


def test_a_share_events(monkeypatch):
    monkeypatch.setattr(dividends, "http_get_json", lambda url: A_SHARE_PAYLOAD)
    events = dividends._a_share_events("600519")
    # 只有第一条有效：每股 28.02423 元
    assert events == [{"date": "2026-06-26", "amount": 28.0242, "currency": "CNY"}]


def test_a_share_events_empty(monkeypatch):
    monkeypatch.setattr(dividends, "http_get_json", lambda url: {"result": None})
    assert dividends._a_share_events("000001") == []


# ---------------------------------------------------------------- 基金解析

FUND_HTML = """
<table class='w782 comm cfxq'><thead><tr><th class='first'>年份</th><th>权益登记日</th><th>除息日</th>
<th>每10份分红</th><th class='last'>分红发放日</th></tr></thead><tbody>
<tr><td align='center'>2026年</td><td align='center'>2026-01-05</td><td align='center'>2026-01-05</td>
<td align='center'>每10份派现金0.5000元</td><td align='center'>2026-01-06</td></tr>
<tr><td align='center'>2024年</td><td align='center'>2024-12-30</td><td align='center'>2024-12-30</td>
<td align='center'>每10份派现金1.0000元</td><td align='center'>2024-12-31</td></tr>
</tbody></table>
"""


def test_fund_events(monkeypatch):
    monkeypatch.setattr(dividends, "http_get", lambda url, headers=None: FUND_HTML)
    events = dividends._fund_events("000011")
    assert events == [
        {"date": "2026-01-05", "amount": 0.05, "currency": "CNY"},
        {"date": "2024-12-30", "amount": 0.1, "currency": "CNY"},
    ]


def test_fund_events_no_dividend(monkeypatch):
    html = "<tbody><tr><td align='center' colspan='5'>暂无分红信息!</td></tr></tbody>"
    monkeypatch.setattr(dividends, "http_get", lambda url, headers=None: html)
    assert dividends._fund_events("110022") == []


# ---------------------------------------------------------------- 港股解析

HK_HTML = """
<table><tbody>
<tr><th>公告日期</th><th>方案</th><th>除净日</th><th>派息日</th><th>过户日期起止日</th><th></th><th>类型</th><th>进度</th><th>以股代息</th></tr>
<tr><td>起始</td><td>截止</td></tr>
<tr><th>2026-03-18</th><td>每股5.3港元</td><td>2026-05-15</td><td>2026-06-01</td><td>2026-05-19</td><td>2026-05-20</td><td>年报</td><td>实施完成</td><td>否</td></tr>
<tr><th>2025-11-13</th><td>不分红</td><td>--</td><td>--</td><td>--</td><td>--</td><td>三季报</td><td>预案</td><td>否</td></tr>
<tr><th>2025-03-19</th><td>每股派0.13125美元</td><td>2025-06-11</td><td>2025-07-10</td><td>--</td><td>--</td><td>年报</td><td>实施完成</td><td>否</td></tr>
<tr><th>2024-03-20</th><td>每股0.5人民币</td><td>2024-05-17</td><td>2024-06-07</td><td>--</td><td>--</td><td>年报</td><td>实施中</td><td>否</td></tr>
</tbody></table>
"""


def test_hk_events(monkeypatch):
    monkeypatch.setattr(dividends, "http_get", lambda url, headers=None: HK_HTML)
    events = dividends._hk_events("00700")
    # 「预案」和「实施中」都不算；港元、美元、人民币三种币种都能解析
    assert events == [
        {"date": "2026-05-15", "amount": 5.3, "currency": "HKD"},
        {"date": "2025-06-11", "amount": 0.13125, "currency": "USD"},
    ]


def test_hk_code_format():
    # 同花顺代码是去前导零补 4 位：00700 -> HK0700，09988 -> HK9988
    assert dividends._THS_HK_URL.format(code=str(int("00700")).zfill(4)).endswith("/HK0700/bonus.html")
    assert dividends._THS_HK_URL.format(code=str(int("09988")).zfill(4)).endswith("/HK9988/bonus.html")


# ---------------------------------------------------------------- 港股 ETF 兜底：GlobalX

GLOBALX_FUNDLIST_HTML = """
<li style="display:none;">
  <a href="https://www.globalxetfs.com.hk/funds/covered-call-etf/">
    <span>3419 HKD </span><h4>Global X HSI Covered Call Active ETF</h4></a>
</li>
<li>
  <table><tr>
    <td><a href="https://www.globalxetfs.com.hk/funds/hscei-covered-call-etf/">
      <span>3416 HKD  / 9416 USD</span></a></td>
    <td><a href="https://www.globalxetfs.com.hk/funds/hscei-covered-call-etf/">
      <h4>Global X HSCEI Covered Call Active ETF</h4></a></td>
  </tr></table>
</li>
"""

GLOBALX_FUND_HTML = """
<ul id="dcal" data-zrchecklist='dividend-records'>
  <li><div class="year">2026</div><ul>
    <li class="clearfix"><span class="df">30 October 2026</span><span class="df">5 November 2026</span><span>0.15</span><span>0%</span><span>100%</span></li>
    <li class="clearfix"><span class="df">30 September 2026</span><span class="df">7 October 2026</span><span>0.15</span><span>0%</span><span>100%</span></li>
  </ul></li>
  <li><div class="year">2025</div><ul>
    <li class="clearfix"><span class="df">31 October 2025</span><span class="df">6 November 2025</span><span>0.14</span><span>0%</span><span>100%</span></li>
  </ul></li>
</ul>
"""


def _globalx_fake_http(url, headers=None):
    if url == dividends._GLOBALX_FUNDLIST_URL:
        return GLOBALX_FUNDLIST_HTML
    if url == dividends._GLOBALX_FUND_URL.format(slug="hscei-covered-call-etf"):
        return GLOBALX_FUND_HTML
    raise AssertionError(f"unexpected url {url}")


def test_globalx_events(monkeypatch):
    """同花顺没数据时兜底 GlobalX：基金列表映射 + 基金页派息历史。"""
    monkeypatch.setattr(dividends, "http_get", _globalx_fake_http)
    events = dividends._globalx_events("03416")  # 带前导零也能归一化
    assert events == [
        {"date": "2026-10-30", "amount": 0.15, "currency": "HKD"},
        {"date": "2026-09-30", "amount": 0.15, "currency": "HKD"},
        {"date": "2025-10-31", "amount": 0.14, "currency": "HKD"},
    ]


def test_globalx_events_not_in_list(monkeypatch):
    """不在 GlobalX 列表里的标的返回空，不重复拉列表。"""
    monkeypatch.setattr(dividends, "http_get", _globalx_fake_http)
    assert dividends._globalx_events("00700") == []
    assert dividends._globalx_events("00700") == []


def test_fetch_events_hk_fallback(monkeypatch):
    """港股先查同花顺，没数据时自动兜底 GlobalX。"""
    monkeypatch.setattr(dividends, "_hk_events", lambda code: [])
    monkeypatch.setattr(dividends, "http_get", _globalx_fake_http)
    events = dividends.fetch_events("HK.3416")
    assert events[0] == {"date": "2026-10-30", "amount": 0.15, "currency": "HKD"}
    assert len(events) == 3


def test_fetch_events_hk_ths_first(monkeypatch):
    """同花顺有数据时不会去拉 GlobalX。"""
    monkeypatch.setattr(dividends, "_hk_events",
                        lambda code: [{"date": "2026-05-15", "amount": 5.3, "currency": "HKD"}])
    monkeypatch.setattr(dividends, "_globalx_events",
                        lambda code: (_ for _ in ()).throw(AssertionError("不应走到兜底")))
    assert dividends.fetch_events("HK.00700") == [{"date": "2026-05-15", "amount": 5.3, "currency": "HKD"}]


# ---------------------------------------------------------------- 美股解析

US_PAYLOAD = {
    "success": True,
    "result": {"data": [
        {"SECURITY_CODE": "AAPL", "EX_DIVIDEND_DATE": "2026-11-12 00:00:00",
         "PLAN_EXPLAIN": "每1股派0.27美元股息", "ASSIGN_TYPE": "Cash"},
        {"SECURITY_CODE": "AAPL", "EX_DIVIDEND_DATE": "2026-08-10 00:00:00",
         "PLAN_EXPLAIN": "每1股派0.25美元股息", "ASSIGN_TYPE": "Cash"},
        # 送股不算现金分红
        {"SECURITY_CODE": "AAPL", "EX_DIVIDEND_DATE": "2020-08-31 00:00:00",
         "PLAN_EXPLAIN": "每1股送3股", "ASSIGN_TYPE": "Stock"},
        # 方案文本解析不了就跳过
        {"SECURITY_CODE": "AAPL", "EX_DIVIDEND_DATE": "2019-01-01 00:00:00",
         "PLAN_EXPLAIN": None, "ASSIGN_TYPE": "Cash"},
    ]},
}


def test_us_events_tries_suffixes(monkeypatch):
    """不知道交易所后缀时按 O -> N -> A 试，第一个有数据的生效并记住。"""
    calls = []

    def fake_one(code, suffix):
        calls.append(suffix)
        if suffix == "O":
            raise UpstreamError("empty")
        if suffix == "N":
            return US_PAYLOAD["result"]["data"]
        return []

    monkeypatch.setattr(dividends, "_us_events_one", fake_one)
    events = dividends._us_events("AAPL")
    assert calls == ["O", "N"]
    assert events == [
        {"date": "2026-11-12", "amount": 0.27, "currency": "USD"},
        {"date": "2026-08-10", "amount": 0.25, "currency": "USD"},
    ]
    # 第二次直接用记住的后缀，不再逐个试
    calls.clear()
    monkeypatch.setattr(dividends, "_us_events_one", lambda code, suffix: calls.append(suffix) or [])
    dividends._us_events("AAPL")
    assert calls == ["N"]
    dividends._us_suffix.clear()


# ---------------------------------------------------------------- 沪深基金识别


def test_is_exchange_fund():
    assert dividends._is_exchange_fund("SH", "510880")   # 红利 ETF
    assert dividends._is_exchange_fund("SH", "588000")   # 科创 50ETF
    assert dividends._is_exchange_fund("SZ", "159915")   # 创业板 ETF
    assert dividends._is_exchange_fund("SZ", "160105")   # LOF
    assert not dividends._is_exchange_fund("SH", "600519")  # 股票
    assert not dividends._is_exchange_fund("SZ", "000001")  # 股票
    assert not dividends._is_exchange_fund("BJ", "920118")  # 北交所只有股票


# ---------------------------------------------------------------- 除息标记


def _quote(market, code, currency, *, time=None, date=None, price_type="realtime"):
    return {"id": f"{market}.{code}", "code": code, "name": "x", "market": market,
            "currency": currency, "priceType": price_type, "price": 1.0, "prevClose": 1.0,
            "exDividend": None, "time": time, "date": date}


def test_mark_skips_a_share(monkeypatch):
    """A 股昨收已由交易所扣除分红，不标记。"""
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-06-26", "amount": 28.0, "currency": "CNY"}])
    quote = _quote("SH", "600519", "CNY", time=1782439200)  # 2026-06-26 10:00 中国时间
    dividends.mark_ex_dividend(quote)
    assert quote["exDividend"] is None


def test_mark_hk_on_ex_date(monkeypatch):
    """港股除息日当天标记每股分红。"""
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-05-15", "amount": 5.3, "currency": "HKD"}])
    quote = _quote("HK", "00700", "HKD", time=1782625600)  # 2026-05-15 10:00 中国时间附近
    import datetime
    # 用真实的中国时间 2026-05-15 12:00（UTC 04:00）
    quote["time"] = int(datetime.datetime(2026, 5, 15, 4, 0, tzinfo=datetime.timezone.utc).timestamp())
    dividends.mark_ex_dividend(quote)
    assert quote["exDividend"] == 5.3


def test_mark_skips_when_currency_mismatch(monkeypatch):
    """分红币种和报价币种不一致时（如港股派美元）无法直接相加，不标记。"""
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-05-15", "amount": 0.13, "currency": "USD"}])
    import datetime
    quote = _quote("HK", "09988", "HKD",
                   time=int(datetime.datetime(2026, 5, 15, 4, 0, tzinfo=datetime.timezone.utc).timestamp()))
    dividends.mark_ex_dividend(quote)
    assert quote["exDividend"] is None


def test_mark_us_uses_new_york_date(monkeypatch):
    """美股按纽约时间判断除息日：2026-11-12 10:00 纽约时间 = UTC 15:00。"""
    import datetime
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-11-12", "amount": 0.27, "currency": "USD"}])
    quote = _quote("US", "AAPL", "USD",
                   time=int(datetime.datetime(2026, 11, 12, 15, 0, tzinfo=datetime.timezone.utc).timestamp()))
    dividends.mark_ex_dividend(quote)
    assert quote["exDividend"] == 0.27


def test_mark_of_fund_uses_nav_date(monkeypatch):
    """场外基金直接用净值日期判断，不看 time。"""
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-01-05", "amount": 0.05, "currency": "CNY"}])
    quote = _quote("OF", "000011", "CNY", date="2026-01-05", price_type="nav")
    dividends.mark_ex_dividend(quote)
    assert quote["exDividend"] == 0.05


def test_mark_skips_money_fund(monkeypatch):
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-01-05", "amount": 0.05, "currency": "CNY"}])
    quote = _quote("OF", "000011", "CNY", date="2026-01-05", price_type="moneyFund")
    dividends.mark_ex_dividend(quote)
    assert quote["exDividend"] is None


# ---------------------------------------------------------------- 事件缓存与排序


def test_fetch_events_cached(monkeypatch):
    """同一标的 6 小时内只抓一次上游；事件按除息日从新到旧排序。"""
    calls = []

    def fake(code):
        calls.append(code)
        return [{"date": "2020-06-24", "amount": 1.0, "currency": "CNY"},
                {"date": "2026-06-26", "amount": 2.0, "currency": "CNY"}]

    monkeypatch.setattr(dividends, "_a_share_events", fake)
    first = dividends.fetch_events("SH.600519")
    second = dividends.fetch_events("SH.600519")
    assert calls == ["600519"]
    assert [e["date"] for e in first] == ["2026-06-26", "2020-06-24"]
    assert second == first


def test_fetch_events_upstream_failure_returns_empty(monkeypatch):
    """上游挂了返回空列表，不抛异常（分红是尽力而为的数据）。"""
    def boom(code):
        raise UpstreamError("timeout")

    monkeypatch.setattr(dividends, "_hk_events", boom)
    assert dividends.fetch_events("HK.00700") == []


def test_get_dividends_batch(monkeypatch):
    monkeypatch.setattr(dividends, "fetch_events",
                        lambda sid: [{"date": "2026-01-05", "amount": 1.0, "currency": "CNY"}]
                        if sid == "SH.600519" else [])
    result = dividends.get_dividends(["SH.600519", "HK.00700"])
    # 没有分红的标的不在结果里
    assert list(result) == ["SH.600519"]
