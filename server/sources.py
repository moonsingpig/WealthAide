"""行情数据源：腾讯和东方财富，互为主备（顺序见 get_quote）；汇率来自腾讯和新浪（见 get_fx_rates）。

本文件只负责向上游取数并解析成统一格式，不包含 HTTP 服务。

标的 ID 是本项目自己定义的，格式为「市场.代码」，与数据源无关：
    SH.600519   上交所（含沪市场内基金、沪 B）
    SZ.000001   深交所（含深市场内基金、深 B）
    BJ.920118   北交所
    HK.00700    港股
    US.AAPL     美股
    OF.000001   场外公募基金（open-end fund）
"""
from __future__ import annotations

import json
import logging
import re
import threading
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from zoneinfo import ZoneInfo

log = logging.getLogger("investaide.sources")

USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/130.0 Safari/537.36"
)
TIMEOUT_SECONDS = 6

MARKETS = ("SH", "SZ", "BJ", "HK", "US", "OF")
_ID_PATTERN = re.compile(r"^(SH|SZ|BJ|HK|US|OF)\.([A-Z0-9_]{1,12})$")

_TZ_CHINA = ZoneInfo("Asia/Shanghai")
_TZ_NEW_YORK = ZoneInfo("America/New_York")


class NotFound(Exception):
    """上游明确表示没有这个标的。"""


class UpstreamError(Exception):
    """上游请求失败，或返回了无法解析的内容。"""


# ---------------------------------------------------------------- 通用工具


def split_id(security_id: str) -> tuple[str, str]:
    """把 'SH.600519' 拆成 ('SH', '600519')，格式不对时抛 ValueError。"""
    match = _ID_PATTERN.match(security_id.strip().upper())
    if not match:
        raise ValueError(f"invalid security id: {security_id!r}")
    return match.group(1), match.group(2)


def currency_of(market: str, code: str) -> str:
    if market == "HK":
        return "HKD"
    if market == "US":
        return "USD"
    if market == "SH" and code.startswith("900"):  # 沪 B 以美元计价
        return "USD"
    if market == "SZ" and code.startswith("200"):  # 深 B 以港币计价
        return "HKD"
    return "CNY"


def to_number(value) -> float | None:
    """上游用 '-'、'--'、'' 或 null 表示没有数据，统一转成 None。"""
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value)
    try:
        return float(str(value).strip().replace(",", ""))
    except ValueError:
        return None


def http_get(url: str, headers: dict | None = None, encoding: str = "utf-8") -> str:
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, **(headers or {})})
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
            return response.read().decode(encoding, errors="replace")
    except (urllib.error.URLError, TimeoutError, OSError) as error:
        raise UpstreamError(f"request failed: {url.split('?')[0]}: {error}") from error


def http_get_json(url: str, headers: dict | None = None) -> dict:
    text = http_get(url, headers)
    try:
        data = json.loads(text)
    except ValueError as error:
        raise UpstreamError(f"not json: {url.split('?')[0]}") from error
    if not isinstance(data, dict):
        raise UpstreamError(f"unexpected json: {url.split('?')[0]}")
    return data


def _base_quote(market: str, code: str, name: str, source: str) -> dict:
    return {
        "id": f"{market}.{code}",
        "code": code,
        "name": name,
        "market": market,
        "currency": currency_of(market, code),
        "priceType": "realtime",  # realtime 实时价 / nav 基金净值 / moneyFund 货币基金
        "price": None,
        "prevClose": None,
        "exDividend": None,  # 报价当天除息、而且昨收没有扣掉分红时的每股分红，见 dividends.mark_ex_dividend
        "change": None,
        "changePercent": None,
        "open": None,
        "high": None,
        "low": None,
        "time": None,  # 报价时间，Unix 秒
        "date": None,  # 基金净值日期 YYYY-MM-DD
        "accNav": None,  # 基金累计净值
        "yieldPer10k": None,  # 货币基金每万份收益
        "sevenDayYield": None,  # 货币基金 7 日年化收益率（%）
        "source": source,
    }


# ---------------------------------------------------------------- 东方财富：代码查询

_EM_SUGGEST_URL = "https://searchapi.eastmoney.com/api/suggest/get"
# 东方财富网页端搜索框公开使用的固定 token。
_EM_SUGGEST_TOKEN = "D43BF722C8E33BDC906FB84D85E326E8"

# 美股在东方财富有三个交易所编号（105 纳斯达克 / 106 纽交所 / 107 美交所）。
# 查询过的代码记在这里，取报价时就不用三个都试。
_us_exchange: dict[str, str] = {}
_us_exchange_lock = threading.Lock()


def _remember_us_exchange(code: str, number: str) -> None:
    with _us_exchange_lock:
        _us_exchange[code] = number


def parse_em_suggest(payload: dict) -> list[dict]:
    """把东方财富搜索结果转成候选标的列表，只保留本项目支持的品种。"""
    rows = (payload.get("QuotationCodeTable") or {}).get("Data") or []
    items = []
    for row in rows:
        code = str(row.get("Code") or "").upper()
        name = str(row.get("Name") or "")
        classify = row.get("Classify")
        number = str(row.get("MktNum") or "")
        type_name = str(row.get("SecurityTypeName") or "")
        if not code or not name:
            continue

        if classify in ("AStock", "BStock", "Fund") and number in ("0", "1"):
            market = "SH" if number == "1" else "SZ"
            kind = "exchangeFund" if classify == "Fund" else "stock"
            if classify == "Fund":
                type_name = "场内基金"
        elif classify == "NEEQ" and type_name == "京A":
            market, kind = "BJ", "stock"
        elif classify == "HK" and number == "116":
            market, kind = "HK", "stock"
        elif classify == "UsStock" and number in ("105", "106", "107"):
            market, kind = "US", "stock"
            _remember_us_exchange(code, number)
        elif classify == "OTCFUND":
            market, kind, type_name = "OF", "fund", "场外基金"
        else:
            continue  # 指数、其他国家市场等暂不支持

        if not _ID_PATTERN.match(f"{market}.{code}"):
            continue
        items.append(
            {
                "id": f"{market}.{code}",
                "code": code,
                "name": name,
                "market": market,
                "kind": kind,
                "typeName": type_name,
                "currency": currency_of(market, code),
            }
        )
    return items


def search(query: str) -> list[dict]:
    """按代码（或名称）查询候选标的。有代码完全一致的结果时，只返回这些。"""
    query = query.strip()
    if not query:
        return []
    # 美股代码里的点在东方财富写作下划线，例如 BRK.B -> BRK_B。
    keyword = query.replace(".", "_")
    url = _EM_SUGGEST_URL + "?" + urllib.parse.urlencode(
        {"input": keyword, "type": "14", "count": "20", "token": _EM_SUGGEST_TOKEN}
    )
    items = parse_em_suggest(http_get_json(url))
    exact = [item for item in items if item["code"] == keyword.upper()]
    return exact or items


# ---------------------------------------------------------------- 东方财富：股票报价

# 用批量接口 ulist.np/get，而不是单只接口 stock/get：
# 实测单只接口会直接断开来自云服务器的连接，批量接口不会。
_EM_QUOTES_URL = "https://push2.eastmoney.com/api/qt/ulist.np/get"
_EM_QUOTES_FIELDS = "f2,f3,f4,f12,f13,f14,f15,f16,f17,f18,f124"
_EM_MARKET_NUMBERS = {"SH": ("1",), "SZ": ("0",), "BJ": ("0",), "HK": ("116",), "US": ("105", "106", "107")}


def parse_em_quotes(market: str, code: str, payload: dict) -> dict:
    """从批量接口的返回里取出指定标的。上游查不到的标的不会出现在结果里。"""
    data = payload.get("data")
    if payload.get("rc") not in (0, 102) or (payload.get("rc") == 0 and not isinstance(data, dict)):
        raise UpstreamError(f"eastmoney quotes: unexpected response rc={payload.get('rc')}")
    rows = (data or {}).get("diff") or []
    numbers = _EM_MARKET_NUMBERS[market]
    row = next(
        (r for r in rows if str(r.get("f12") or "").upper() == code and str(r.get("f13")) in numbers),
        None,
    )
    if row is None:
        raise NotFound(f"{market}.{code}")
    name = str(row.get("f14") or "")
    if not name:
        raise UpstreamError("eastmoney quotes: missing name")
    if market == "US":
        _remember_us_exchange(code, str(row.get("f13")))
    quote = _base_quote(market, code, name, "eastmoney")
    quote.update(
        price=to_number(row.get("f2")),
        changePercent=to_number(row.get("f3")),
        change=to_number(row.get("f4")),
        high=to_number(row.get("f15")),
        low=to_number(row.get("f16")),
        open=to_number(row.get("f17")),
        prevClose=to_number(row.get("f18")),
    )
    timestamp = to_number(row.get("f124"))
    quote["time"] = int(timestamp) if timestamp else None
    return quote


def em_market_numbers(market: str, code: str) -> tuple[str, ...]:
    """这个标的在东方财富的市场编号。美股已经知道在哪个交易所的只有那一个，不知道的三个都列出。"""
    if market == "US":
        with _us_exchange_lock:
            known = _us_exchange.get(code)
        if known:
            return (known,)
    return _EM_MARKET_NUMBERS[market]


def em_stock_quote(market: str, code: str) -> dict:
    # 美股不知道在哪个交易所时，把三个编号放在同一次请求里。
    numbers = em_market_numbers(market, code)
    url = _EM_QUOTES_URL + "?" + urllib.parse.urlencode(
        {
            "fltt": "2",
            "invt": "2",
            "fields": _EM_QUOTES_FIELDS,
            "secids": ",".join(f"{number}.{code}" for number in numbers),
        }
    )
    return parse_em_quotes(market, code, http_get_json(url))


# ---------------------------------------------------------------- 东方财富：场外基金

_EM_FUND_URL = "https://fundmobapi.eastmoney.com/FundMNewApi/FundMNFInfo"
_EM_FUND_HISTORY_URL = "https://api.fund.eastmoney.com/f10/lsjz"


def parse_em_fund(code: str, payload: dict) -> dict:
    """解析基金最新净值。货币基金需要再用 mark_money_fund 修正。"""
    rows = payload.get("Datas") or []
    row = next((r for r in rows if str(r.get("FCODE")) == code), None)
    if row is None:
        raise NotFound(f"OF.{code}")
    name = str(row.get("SHORTNAME") or "")
    nav = to_number(row.get("NAV"))
    if not name or nav is None:
        raise UpstreamError("eastmoney fund: missing name or nav")
    quote = _base_quote("OF", code, name, "eastmoney")
    percent = to_number(row.get("NAVCHGRT"))
    quote.update(
        priceType="nav",
        price=nav,
        changePercent=percent,
        accNav=to_number(row.get("ACCNAV")),
        date=row.get("PDATE") or None,
    )
    if percent is not None and percent > -100:
        previous = round(nav / (1 + percent / 100), 4)
        quote["prevClose"] = previous
        quote["change"] = round(nav - previous, 4)
    return quote


def mark_money_fund(quote: dict) -> dict:
    """货币基金每份恒为 1 元；上游“净值”栏其实是每万份收益和 7 日年化。"""
    quote.update(
        priceType="moneyFund",
        yieldPer10k=quote["price"],
        sevenDayYield=quote["accNav"],
        price=1.0,
        prevClose=1.0,
        change=0.0,
        changePercent=0.0,
        accNav=None,
    )
    return quote


# 一只基金是不是货币基金不会变，查过一次就记住，刷新关注列表时不用反复确认。
_money_fund_flags: dict[str, bool] = {}


def _em_fund_is_money_fund(code: str) -> bool:
    if code not in _money_fund_flags:
        url = _EM_FUND_HISTORY_URL + "?" + urllib.parse.urlencode(
            {"fundCode": code, "pageIndex": "1", "pageSize": "1"}
        )
        payload = http_get_json(url, {"Referer": "https://fundf10.eastmoney.com/"})
        _money_fund_flags[code] = ((payload.get("Data") or {}).get("SYType") or "") == "每万份收益"
    return _money_fund_flags[code]


def _em_fund_payload(codes: list[str]) -> dict:
    url = _EM_FUND_URL + "?" + urllib.parse.urlencode(
        {
            "pageIndex": "1",
            "pageSize": str(max(len(codes), 10)),
            "plat": "Android",
            "appType": "ttjj",
            "product": "EFund",
            "Version": "1",
            "deviceid": "investaide",
            "Fcodes": ",".join(codes),
        }
    )
    return http_get_json(url)


def _em_fund_from_payload(code: str, payload: dict) -> dict:
    quote = parse_em_fund(code, payload)
    # 普通基金一定有日涨跌幅；没有的才去确认是不是货币基金。
    if quote["changePercent"] is None and _em_fund_is_money_fund(code):
        mark_money_fund(quote)
    return quote


def em_fund_quote(code: str) -> dict:
    return _em_fund_from_payload(code, _em_fund_payload([code]))


def em_fund_quotes(keys: list[tuple[str, str]]) -> dict[str, dict]:
    """一次请求取多只场外基金的净值，返回 {标的 ID: 报价}。查不到的基金不在结果里。"""
    codes = [code for _, code in keys]
    payload = _em_fund_payload(codes)
    quotes = {}
    for code in codes:
        try:
            quotes[f"OF.{code}"] = _em_fund_from_payload(code, payload)
        except (NotFound, UpstreamError):
            continue
    return quotes


# ---------------------------------------------------------------- 腾讯

_TENCENT_URL = "https://qt.gtimg.cn/q="
# 港股用 r_hk 前缀（实时行情）。
_TENCENT_PREFIX = {"SH": "sh", "SZ": "sz", "BJ": "bj", "HK": "r_hk", "US": "us", "OF": "jj"}
_TENCENT_LINE = re.compile(r'v_([A-Za-z0-9_.]+)="([^"]*)"')


def _tencent_time(market: str, text: str) -> int | None:
    text = text.strip()
    formats = {"HK": "%Y/%m/%d %H:%M:%S", "US": "%Y-%m-%d %H:%M:%S"}
    zone = _TZ_NEW_YORK if market == "US" else _TZ_CHINA
    try:
        moment = datetime.strptime(text, formats.get(market, "%Y%m%d%H%M%S"))
    except ValueError:
        return None
    return int(moment.replace(tzinfo=zone).timestamp())


def parse_tencent(market: str, code: str, text: str) -> dict:
    match = _TENCENT_LINE.search(text)
    if not match or match.group(1) == "pv_none_match":
        raise NotFound(f"{market}.{code}")
    fields = match.group(2).split("~")

    if market == "OF":
        if len(fields) < 9 or not fields[1]:
            raise NotFound(f"{market}.{code}")
        nav = to_number(fields[5])
        if not nav:  # 腾讯对货币基金只返回 0，无法使用
            raise UpstreamError("tencent fund: no nav")
        quote = _base_quote(market, code, fields[1], "tencent")
        percent = to_number(fields[7])
        quote.update(
            priceType="nav",
            price=nav,
            accNav=to_number(fields[6]),
            changePercent=round(percent, 2) if percent is not None else None,
            date=fields[8] or None,
        )
        if percent is not None and percent > -100:
            previous = round(nav / (1 + percent / 100), 4)
            quote["prevClose"] = previous
            quote["change"] = round(nav - previous, 4)
        return quote

    if len(fields) < 35 or not fields[1]:
        raise NotFound(f"{market}.{code}")
    quote = _base_quote(market, code, fields[1], "tencent")
    quote.update(
        price=to_number(fields[3]) or None,
        prevClose=to_number(fields[4]) or None,
        open=to_number(fields[5]) or None,
        change=to_number(fields[31]),
        changePercent=to_number(fields[32]),
        high=to_number(fields[33]) or None,
        low=to_number(fields[34]) or None,
        time=_tencent_time(market, fields[30]),
    )
    if quote["price"] is None:  # 停牌等没有现价的情况，涨跌数据没有意义
        quote["change"] = quote["changePercent"] = None
    return quote


def _tencent_symbol(market: str, code: str) -> str:
    """腾讯的代码写法，例如 sh600519、r_hk00700、usBRK.B、jj000001。"""
    return _TENCENT_PREFIX[market] + (code.replace("_", ".") if market == "US" else code)


def tencent_quote(market: str, code: str) -> dict:
    text = http_get(_TENCENT_URL + urllib.parse.quote(_tencent_symbol(market, code)), encoding="gbk")
    return parse_tencent(market, code, text)


def tencent_quotes(keys: list[tuple[str, str]]) -> dict[str, dict]:
    """一次请求取多个标的的报价，返回 {标的 ID: 报价}。查不到的标的不在结果里。"""
    by_symbol = {_tencent_symbol(market, code).lower(): (market, code) for market, code in keys}
    symbols = ",".join(urllib.parse.quote(_tencent_symbol(market, code)) for market, code in keys)
    text = http_get(_TENCENT_URL + symbols, encoding="gbk")
    quotes = {}
    for line in _TENCENT_LINE.finditer(text):
        key = by_symbol.get(line.group(1).lower())
        if key is None:
            continue
        try:
            quotes[f"{key[0]}.{key[1]}"] = parse_tencent(key[0], key[1], line.group(0))
        except (NotFound, UpstreamError):
            continue
    return quotes


# ---------------------------------------------------------------- 历史价格（K线）

# 腾讯 K线接口，不复权（分红在收益计算里单独加，见 HoldingProfit.compute）。
# 沪深/北交/港股的代码写法与报价一致；美股必须带交易所后缀才有完整数据。
_TENCENT_KLINE_URL = "https://ifzq.gtimg.cn/appstock/app/kline/kline"
_TENCENT_KLINE_PREFIX = {"SH": "sh", "SZ": "sz", "BJ": "bj", "HK": "hk"}
_US_KLINE_SUFFIXES = (".OQ", ".N", ".A")  # 纳斯达克 / 纽交所 / 美交所
DAY_HISTORY_COUNT = 400           # 日线返回最近约 400 个交易日（约 19 个月）
MONTH_HISTORY_COUNT = 360         # 月线最多 360 根（约 30 年）
MONTH_FALLBACK_DAY_COUNT = 1200   # 月线接口不可用时（如北交所）用日线聚合

# 一只美股在哪个交易所不会变，查过一次就记住。
_us_kline_suffix: dict[str, str] = {}
_us_kline_suffix_lock = threading.Lock()

_DATE_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_HISTORY_STALE_DAYS = 15


def _parse_kline_rows(rows) -> list[dict]:
    """腾讯/聚合出来的 K线行：[日期, 开盘, 收盘, 最高, 最低, 成交量, ...]，取日期和收盘价。"""
    points = []
    for row in rows:
        if not isinstance(row, list) or len(row) < 3:
            continue
        date = str(row[0])
        close = to_number(row[2])
        if _DATE_PATTERN.match(date) and close is not None and close > 0:
            points.append({"date": date, "close": close})
    return points


def _aggregate_month(points: list[dict]) -> list[dict]:
    """把日线聚合成月线：每个月最后一个交易日收盘。"""
    by_month: dict[str, dict] = {}
    for point in points:  # 输入按日期升序，后面的覆盖前面的
        by_month[point["date"][:7]] = point
    return [by_month[key] for key in sorted(by_month)]


def _history_usable(points: list[dict], granularity: str) -> bool:
    """判断 K线结果是否完整。腾讯对不认识的 symbol 会返回 2 行残缺数据（一行远古一行今天）。"""
    min_rows = 5 if granularity == "day" else 3
    if len(points) < min_rows:
        return False
    if granularity == "day":
        try:
            last = datetime.fromisoformat(points[-1]["date"])
        except ValueError:
            return False
        today = datetime.now(_TZ_CHINA).date()
        if (today - last.date()).days > _HISTORY_STALE_DAYS:
            return False
    return True


def _tencent_kline(symbol: str, granularity: str, count: int) -> list[dict]:
    """取一个 symbol 的 K线，返回升序的 [{date, close}]。北交所月线等接口残缺时返回残缺结果。"""
    url = _TENCENT_KLINE_URL + "?" + urllib.parse.urlencode({"param": f"{symbol},{granularity},,,{count}"})
    payload = http_get_json(url)
    node = (payload.get("data") or {}).get(symbol)
    if not isinstance(node, dict):
        return []
    return _parse_kline_rows(node.get(granularity) or [])


def _us_history(code: str, granularity: str) -> list[dict]:
    """美股历史：腾讯 K线必须带交易所后缀，依次试 .OQ/.N/.A；都不行时用 Nasdaq API 兜底。"""
    count = DAY_HISTORY_COUNT if granularity == "day" else MONTH_HISTORY_COUNT
    base = "us" + code.replace("_", ".")
    with _us_kline_suffix_lock:
        known = _us_kline_suffix.get(code)
    suffixes = ([known] if known else []) + [s for s in _US_KLINE_SUFFIXES if s != known]
    for suffix in suffixes:
        try:
            points = _tencent_kline(base + suffix, granularity, count)
        except UpstreamError:
            continue
        if _history_usable(points, granularity):
            with _us_kline_suffix_lock:
                _us_kline_suffix[code] = suffix
            return points
    # 腾讯拿不到时用 Nasdaq API（日线，约 10 年），月线由日线聚合
    points = _nasdaq_history(code)
    if granularity == "month":
        points = _aggregate_month(points)[-MONTH_HISTORY_COUNT:]
    return points


def _nasdaq_history(code: str) -> list[dict]:
    """Nasdaq 官网 API 的美股日线，腾讯拿不到时的兜底。日期 MM/DD/YYYY，按日期从近到远。"""
    symbol = code.replace("_", "/")  # BRK_B -> BRK/B，Nasdaq 的写法
    url = f"https://api.nasdaq.com/api/quote/{urllib.parse.quote(symbol)}/historical?assetclass=stocks&limit=5000"
    payload = http_get_json(url, {"Accept": "application/json"})
    rows = (((payload.get("data") or {}).get("tradesTable") or {}).get("rows")) or []
    points = []
    for row in rows:
        try:
            date = datetime.strptime(str(row.get("date") or ""), "%m/%d/%Y").strftime("%Y-%m-%d")
        except ValueError:
            continue
        close = to_number(str(row.get("close") or "").lstrip("$"))
        if close is not None and close > 0:
            points.append({"date": date, "close": close})
    points.reverse()  # 接口是从近到远，翻成升序
    return points


# ---------------------------------------------------------------- 场外基金历史净值

_OF_HISTORY_URL = "https://fund.eastmoney.com/pingzhongdata/{}.js"


def parse_of_history(text: str) -> list[dict]:
    """解析天天基金 pingzhongdata 里的单位净值序列（x 是毫秒时间戳，y 是单位净值）。
    货币基金没有这个序列（每份恒为 1 元），返回空列表，客户端用现价合成常数序列。"""
    start = text.find("Data_netWorthTrend")
    if start < 0:
        return []
    bracket = text.find("[", start)
    end = text.find("];", bracket)
    if bracket < 0 or end < 0:
        raise UpstreamError("of history: unexpected pingzhongdata format")
    try:
        rows = json.loads(text[bracket:end + 1])
    except ValueError as error:
        raise UpstreamError("of history: bad netWorthTrend json") from error
    points = []
    for row in rows:
        try:
            date = datetime.fromtimestamp(row["x"] / 1000, tz=_TZ_CHINA).date().isoformat()
            close = float(row["y"])
        except (TypeError, ValueError, KeyError):
            continue
        if close > 0:
            points.append({"date": date, "close": close})
    return points


def get_history(security_id: str, granularity: str) -> list[dict]:
    """取一个标的的历史收盘价，升序 [{date: YYYY-MM-DD, close}]。
    granularity 是 day（最近约 19 个月日线）或 month（最长约 30 年月线）。
    场外货币基金没有净值序列，返回空列表。"""
    market, code = split_id(security_id)
    count = DAY_HISTORY_COUNT if granularity == "day" else MONTH_HISTORY_COUNT
    if market == "OF":
        points = parse_of_history(
            http_get(_OF_HISTORY_URL.format(code), {"Referer": "https://fund.eastmoney.com/"}))
        if granularity == "month":
            points = _aggregate_month(points)
        return points[-count:]
    if market == "US":
        return _us_history(code, granularity)
    symbol = _TENCENT_KLINE_PREFIX[market] + code
    points = _tencent_kline(symbol, granularity, count)
    if granularity == "month" and not _history_usable(points, granularity):
        # 北交所等月线接口残缺时，用日线聚合
        daily = _tencent_kline(symbol, "day", MONTH_FALLBACK_DAY_COUNT)
        points = _aggregate_month(daily)[-count:]
    return points


# ---------------------------------------------------------------- 汇率

# 1 单位外币值多少人民币。腾讯为主，新浪为备用（都在云服务器上实测可用）。
_TENCENT_FX_SYMBOLS = {"whUSDCNY": "USD", "whHKDCNY": "HKD"}
_SINA_FX_URL = "https://hq.sinajs.cn/list=fx_susdcny,fx_shkdcny"
_SINA_FX_SYMBOLS = {"fx_susdcny": "USD", "fx_shkdcny": "HKD"}
_SINA_LINE = re.compile(r'hq_str_(\w+)="([^"]*)"')


def _fx_result(rates: dict[str, float], moment: int | None, source: str) -> dict:
    if set(rates) != {"USD", "HKD"}:
        raise UpstreamError(f"{source} fx: incomplete rates {sorted(rates)}")
    return {"base": "CNY", "rates": {"CNY": 1.0, **rates}, "time": moment, "source": source}


def parse_tencent_fx(text: str) -> dict:
    rates, moment = {}, None
    for line in _TENCENT_LINE.finditer(text):
        currency = _TENCENT_FX_SYMBOLS.get(line.group(1))
        fields = line.group(2).split("~")
        rate = to_number(fields[3]) if len(fields) > 5 else None
        if currency and rate and rate > 0:
            rates[currency] = rate
            moment = _tencent_time("SH", fields[5]) or moment
    return _fx_result(rates, moment, "tencent")


def parse_sina_fx(text: str) -> dict:
    rates, moment = {}, None
    for line in _SINA_LINE.finditer(text):
        currency = _SINA_FX_SYMBOLS.get(line.group(1).lower())
        fields = line.group(2).split(",")
        rate = to_number(fields[8]) if len(fields) > 8 else None
        if currency and rate and rate > 0:
            rates[currency] = round(rate, 6)
            try:
                stamp = datetime.strptime(f"{fields[-1]} {fields[0]}", "%Y-%m-%d %H:%M:%S")
                moment = int(stamp.replace(tzinfo=_TZ_CHINA).timestamp())
            except ValueError:
                pass
    return _fx_result(rates, moment, "sina")


def get_fx_rates() -> dict:
    """最新汇率：{"base": "CNY", "rates": {"CNY": 1.0, "USD": 美元兑人民币, "HKD": 港元兑人民币}, ...}。"""
    providers = (
        ("tencent", lambda: parse_tencent_fx(http_get(_TENCENT_URL + ",".join(_TENCENT_FX_SYMBOLS), encoding="gbk"))),
        ("sina", lambda: parse_sina_fx(
            http_get(_SINA_FX_URL, {"Referer": "https://finance.sina.com.cn"}, encoding="gbk"))),
    )
    failures = []
    for name, fetch in providers:
        try:
            return fetch()
        except UpstreamError as error:
            log.warning("%s fx failed: %s", name, error)
            failures.append(f"{name}: {error}")
    raise UpstreamError("; ".join(failures))


# ---------------------------------------------------------------- 对外入口


def get_quote(security_id: str) -> dict:
    """取一个标的的最新报价：先问主数据源，失败或查不到再问备用数据源。

    主备顺序按在云服务器上的实测结果确定：
      - 股票：腾讯为主。东方财富的股票行情域名会封云服务器 IP，只作备用。
      - 场外基金：东方财富为主（信息更全，支持货币基金），腾讯为备用。
    """
    market, code = split_id(security_id)
    if market == "OF":
        providers = (("eastmoney", lambda: em_fund_quote(code)), ("tencent", lambda: tencent_quote(market, code)))
    else:
        providers = (("tencent", lambda: tencent_quote(market, code)), ("eastmoney", lambda: em_stock_quote(market, code)))

    not_found = False
    failures = []
    for name, fetch in providers:
        try:
            return fetch()
        except NotFound:
            # 两家覆盖范围不完全相同，一家查不到时还要问另一家。
            not_found = True
        except UpstreamError as error:
            log.warning("%s failed for %s: %s", name, security_id, error)
            failures.append(f"{name}: {error}")
    if not_found:
        raise NotFound(security_id)
    raise UpstreamError("; ".join(failures))


_BATCH_SIZE = 50


def get_quotes(security_ids: list[str]) -> dict[str, dict]:
    """取多个标的的最新报价，返回 {标的 ID: 报价}。取不到的标的不在结果里。

    主数据源一次请求取一批（主备顺序与 get_quote 相同）；
    这一步没取到的标的，再逐个问备用数据源。
    """
    keys = [split_id(security_id) for security_id in security_ids]
    quotes: dict[str, dict] = {}
    groups = (
        ("tencent", tencent_quotes, [key for key in keys if key[0] != "OF"]),
        ("eastmoney", em_fund_quotes, [key for key in keys if key[0] == "OF"]),
    )
    for name, fetch, group in groups:
        for start in range(0, len(group), _BATCH_SIZE):
            try:
                quotes.update(fetch(group[start:start + _BATCH_SIZE]))
            except UpstreamError as error:
                log.warning("%s batch failed: %s", name, error)

    def backup(key: tuple[str, str]) -> dict | None:
        market, code = key
        try:
            return tencent_quote(market, code) if market == "OF" else em_stock_quote(market, code)
        except (NotFound, UpstreamError):
            return None

    missing = [key for key in keys if f"{key[0]}.{key[1]}" not in quotes]
    if missing:
        with ThreadPoolExecutor(max_workers=8) as pool:
            for key, quote in zip(missing, pool.map(backup, missing)):
                if quote is not None:
                    quotes[f"{key[0]}.{key[1]}"] = quote
    return quotes
