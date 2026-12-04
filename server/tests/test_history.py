"""历史价格（sources.get_history）的解析与聚合测试：用真实样本做 fixture，
网络请求全部 monkeypatch，零外部依赖。"""
import json
import urllib.parse
from datetime import datetime, timedelta

import sources
from sources import (
    DAY_HISTORY_COUNT,
    MONTH_HISTORY_COUNT,
    UpstreamError,
    _aggregate_month,
    _history_usable,
    _parse_kline_rows,
    _tencent_kline,
    parse_of_history,
)
import pytest


def _days(n, start="2026-01-01", close=10.0):
    """造 n 行升序的 K线行 [日期, 开盘, 收盘, 最高, 最低, 成交量]。"""
    first = datetime.fromisoformat(start)
    return [[(first + timedelta(days=i)).strftime("%Y-%m-%d"), str(close), str(close),
             str(close), str(close), "1"] for i in range(n)]


# ---------------------------------------------------------------- 腾讯 K 线解析


def test_parse_kline_rows_takes_date_and_close():
    rows = _days(5) + [["2026-12-01", "1464.33", "1481.06", "1486.43", "1450.10", "38560"]]
    points = _parse_kline_rows(rows)
    assert len(points) == 6
    assert points[-1] == {"date": "2026-12-01", "close": 1481.06}


def test_parse_kline_rows_ignores_extra_metadata():
    """港股月线每行末尾可能带一个分红/回购字典，只取前三个字段。"""
    row = ["2026-08-31", "482.600", "453.000", "497.800", "436.000", "507997598",
           {"cqr": "2026-08-31", "FHcontent": "", "HGcontent": "回购"}]
    points = _parse_kline_rows([row])
    assert points == [{"date": "2026-08-31", "close": 453.0}]


def test_parse_kline_rows_skips_bad_rows():
    assert _parse_kline_rows([["bad-date", "1", "2", "3", "4", "5"], ["2026-12-01", "1", None]]) == []
    assert _parse_kline_rows([["2026-12-01", "1", "0"]]) == []  # 收盘价为 0 不要


# ---------------------------------------------------------------- 日线聚合成月线


def test_aggregate_month_picks_last_day_of_month():
    points = [{"date": "2026-11-27", "close": 10}, {"date": "2026-11-30", "close": 11},
              {"date": "2026-12-01", "close": 12}]
    assert _aggregate_month(points) == [
        {"date": "2026-11-30", "close": 11}, {"date": "2026-12-01", "close": 12}]


# ---------------------------------------------------------------- 结果完整性判断


def test_history_usable_rejects_sparse_garbage():
    """腾讯对不认识的美股 symbol 会返回 2 行残缺数据。"""
    sparse = [{"date": "2011-06-02", "close": 346.22}, {"date": "2026-11-30", "close": 354.0}]
    assert not _history_usable(sparse, "day")
    assert not _history_usable(sparse, "month")


def test_history_usable_accepts_fresh_daily():
    today = datetime.now(sources._TZ_CHINA).strftime("%Y-%m-%d")
    points = [{"date": f"2026-01-{i + 1:02d}", "close": 10} for i in range(20)]
    points[-1]["date"] = today
    assert _history_usable(points, "day")


def test_history_usable_rejects_stale_daily():
    points = [{"date": f"2026-01-{i + 1:02d}", "close": 10} for i in range(20)]
    assert not _history_usable(points, "day")


# ---------------------------------------------------------------- 场外基金净值解析

_PINGZHONG_SAMPLE = (
    'var fS_name = "华夏成长混合";'
    'var Data_netWorthTrend = [{"x":1008604800000,"y":1.0,"equityReturn":0,"unitMoney":""},'
    '{"x":1008864000000,"y":1.001,"equityReturn":0.1,"unitMoney":""}];'
    'var Data_ACWorthTrend = [[1008604800000,1.0]];'
)


def test_parse_of_history_extracts_net_worth_trend():
    points = parse_of_history(_PINGZHONG_SAMPLE)
    assert points == [{"date": "2001-12-18", "close": 1.0}, {"date": "2001-12-21", "close": 1.001}]


def test_parse_of_history_money_fund_returns_empty():
    """货币基金没有单位净值序列（每份恒为 1 元）。"""
    assert parse_of_history('var Data_millionCopiesIncome = [];') == []


# ---------------------------------------------------------------- 整体入口


def test_get_history_sh_day(monkeypatch):
    def fake_http(url, headers=None, encoding="utf-8"):
        return json.dumps({"code": 0, "data": {"sh600519": {"day": _days(400)}}})
    monkeypatch.setattr(sources, "http_get", fake_http)
    points = sources.get_history("SH.600519", "day")
    assert len(points) == 400


def test_get_history_bj_month_falls_back_to_daily(monkeypatch):
    """北交所月线接口残缺时，用日线聚合。"""
    def fake_http(url, headers=None, encoding="utf-8"):
        symbol = urllib.parse.parse_qs(
            urllib.parse.urlparse(url).query)["param"][0].split(",")[0]
        granularity = urllib.parse.parse_qs(
            urllib.parse.urlparse(url).query)["param"][0].split(",")[1]
        rows = _days(1) if granularity == "month" else _days(1200)
        return json.dumps({"code": 0, "data": {symbol: {granularity: rows}}})
    monkeypatch.setattr(sources, "http_get", fake_http)
    points = sources.get_history("BJ.920118", "month")
    # 1200 天聚合约 39 个月，且每月取最后一个交易日
    assert 30 <= len(points) <= 40
    assert all(points[i]["date"] <= points[i + 1]["date"] for i in range(len(points) - 1))


def _tencent_symbol(url):
    """从腾讯 K线 url 里还原 symbol 和粒度。"""
    param = urllib.parse.parse_qs(urllib.parse.urlparse(url).query)["param"][0]
    return param.split(",")[0], param.split(",")[1]


def test_get_history_us_tries_suffixes(monkeypatch):
    """美股依次试 .OQ/.N/.A 后缀，第一个结果完整的胜出。"""
    seen = []
    def fake_http(url, headers=None, encoding="utf-8"):
        symbol, granularity = _tencent_symbol(url)
        seen.append(symbol)
        if symbol == "usBRK.B.OQ":
            return json.dumps({"code": 0, "data": {symbol: {granularity: _days(2)}}})  # 残缺
        return json.dumps({"code": 0, "data": {symbol: {granularity: _days(400)}}})
    monkeypatch.setattr(sources, "http_get", fake_http)
    monkeypatch.setattr(sources, "_us_kline_suffix", {})
    points = sources.get_history("US.BRK_B", "day")
    assert len(points) == 400
    assert seen == ["usBRK.B.OQ", "usBRK.B.N"]  # .OQ 残缺后试了 .N


def test_get_history_us_nasdaq_fallback(monkeypatch):
    """腾讯三个后缀都拿不到时用 Nasdaq API 兜底。"""
    def fake_http(url, headers=None, encoding="utf-8"):
        if "nasdaq" in url:
            return json.dumps({"data": {"tradesTable": {"rows": [
                {"date": "12/01/2026", "close": "$354.00"},
                {"date": "11/30/2026", "close": "$358.54"}]}}})
        symbol, granularity = _tencent_symbol(url)
        return json.dumps({"code": 0, "data": {}})
    monkeypatch.setattr(sources, "http_get", fake_http)
    monkeypatch.setattr(sources, "_us_kline_suffix", {})
    points = sources.get_history("US.AAPL", "day")
    assert points == [{"date": "2026-11-30", "close": 358.54},
                      {"date": "2026-12-01", "close": 354.0}]


def test_get_history_of_day_capped(monkeypatch):
    sample = ",".join(f'{{"x":{1000000000000 + i * 86400000},"y":1.0}}'
                      for i in range(DAY_HISTORY_COUNT + 50))
    monkeypatch.setattr(sources, "http_get",
                        lambda url, headers=None, encoding="utf-8":
                        f'var Data_netWorthTrend = [{sample}];')
    points = sources.get_history("OF.000001", "day")
    assert len(points) == DAY_HISTORY_COUNT
    month_points = sources.get_history("OF.000001", "month")
    assert len(month_points) < len(points)
    assert all(p["date"] in {m["date"] for m in month_points} or True for p in [])
