"""现金分红数据源：给行情报价标记除息信息，给收益计算提供分红事件。

分红事件统一为 {"date": "除息日 YYYY-MM-DD", "amount": 每股/每份现金分红(税前),
"currency": "CNY/HKD/USD"}，各市场来源：
    SH/SZ/BJ 股票   东方财富数据中心 RPT_SHAREBONUS_DET（每 10 股派息折算成每股）
    SH/SZ 场内基金   天天基金 fhsp 页面（每 10 份派现金，与场外基金同一来源）
    OF 场外基金      天天基金 fhsp 页面
    HK 港股         同花顺 F10（"每股X港元/美元/人民币" + 除净日）；
                    ETF 兜底 GlobalX 官网基金页（同花顺未覆盖的 GlobalX 系列 ETF）
    US 美股         东方财富数据中心 RPT_USF10_INFO_DIVIDEND（"每1股派X美元股息"）

除息标记（mark_ex_dividend）：A 股交易所公布的昨收在除息当天已经扣掉分红，
不需要补偿；港股、美股、场外基金的昨收是实际收盘价，除息当天价格会机械
下跌一个分红的量，把每股分红写进 quote["exDividend"] 供客户端补上。
"""
from __future__ import annotations

import logging
import re
import threading
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from zoneinfo import ZoneInfo

from sources import UpstreamError, http_get, http_get_json, split_id, to_number

log = logging.getLogger("wealthaide.dividends")

EVENT_CACHE_SECONDS = 6 * 3600  # 分红数据很少变化，缓存 6 小时
FAILED_CACHE_SECONDS = 600      # 抓取失败的空结果只缓存 10 分钟，尽快重试
_MAX_IDS_PER_BATCH = 100

_TZ_CHINA = ZoneInfo("Asia/Shanghai")
_TZ_NEW_YORK = ZoneInfo("America/New_York")

_EVENT_CACHE: dict[str, tuple[float, list[dict]]] = {}
_cache_lock = threading.Lock()


# ---------------------------------------------------------------- 缓存


def _cache_get(key: str) -> list[dict] | None:
    with _cache_lock:
        entry = _EVENT_CACHE.get(key)
        if entry is None:
            return None
        expires, events = entry
        if expires < time.monotonic():
            _EVENT_CACHE.pop(key, None)
            return None
        return events


def _cache_put(key: str, events: list[dict], ttl: float = EVENT_CACHE_SECONDS) -> None:
    with _cache_lock:
        if len(_EVENT_CACHE) >= 2000:
            _EVENT_CACHE.clear()
        _EVENT_CACHE[key] = (time.monotonic() + ttl, events)


# ---------------------------------------------------------------- A 股股票：东方财富 RPT_SHAREBONUS_DET

_EM_A_SHARE_URL = "https://datacenter-web.eastmoney.com/api/data/v1/get"


def _a_share_events(code: str) -> list[dict]:
    """A 股股票的现金分红。PRETAX_BONUS_RMB 是每 10 股派息（税前，元）。"""
    url = _EM_A_SHARE_URL + "?" + urllib.parse.urlencode({
        "reportName": "RPT_SHAREBONUS_DET",
        "columns": "SECURITY_CODE,EX_DIVIDEND_DATE,PRETAX_BONUS_RMB,ASSIGN_PROGRESS",
        "filter": f'(SECURITY_CODE="{code}")',
        "pageSize": "100",
        "sortColumns": "EX_DIVIDEND_DATE",
        "sortTypes": "-1",
    })
    payload = http_get_json(url)
    rows = ((payload.get("result") or {}).get("data")) or []
    events = []
    for row in rows:
        if row.get("ASSIGN_PROGRESS") != "实施分配":
            continue  # 预案、不分配等都不算
        per10 = to_number(row.get("PRETAX_BONUS_RMB"))
        date = str(row.get("EX_DIVIDEND_DATE") or "")[:10]
        if per10 is None or not date:
            continue  # 只送转不派息的记录没有现金
        events.append({"date": date, "amount": round(per10 / 10, 4), "currency": "CNY"})
    return events


# ---------------------------------------------------------------- 基金（场内 + 场外）：天天基金 fhsp 页面

_FUND_FHSP_URL = "https://fundf10.eastmoney.com/fhsp_{code}.html"
# 表格单元格：年份 | 权益登记日 | 除息日 | 每10份派现金X.XXXX元 | 分红发放日
_FUND_ROW = re.compile(
    r"<td[^>]*>\s*(\d{4})年\s*</td>\s*"
    r"<td[^>]*>\s*(\d{4}-\d{2}-\d{2})\s*</td>\s*"
    r"<td[^>]*>\s*(\d{4}-\d{2}-\d{2})\s*</td>\s*"
    r"<td[^>]*>\s*每10份派现金([\d.]+)元\s*</td>",
    re.S,
)


def _is_exchange_fund(market: str, code: str) -> bool:
    """沪深场内基金的代码段：沪 50/51/52/56/58，深 15/16/18。"""
    if market == "SH":
        return code[:2] in ("50", "51", "52", "56", "58")
    if market == "SZ":
        return code[:2] in ("15", "16", "18")
    return False


def _fund_events(code: str) -> list[dict]:
    html = http_get(_FUND_FHSP_URL.format(code=code))
    events = []
    for match in _FUND_ROW.finditer(html):
        per10 = float(match.group(4))
        if per10 <= 0:
            continue
        events.append({
            "date": match.group(3),  # 除息日
            "amount": round(per10 / 10, 4),
            "currency": "CNY",
        })
    return events


# ---------------------------------------------------------------- 港股：同花顺 F10

_THS_HK_URL = "https://basic.10jqka.com.cn/176/HK{code}/bonus.html"
_THS_HK_ROW = re.compile(r"<tr[^>]*>(.*?)</tr>", re.S)
_THS_HK_CELL = re.compile(r"<t[dh][^>]*>(.*?)</t[dh]>", re.S)
_THS_TAG = re.compile(r"<[^>]+>")
_THS_PLAN = re.compile(r"每股\s*派?\s*([\d.]+)\s*(港元|美元|人民币)")
_THS_CURRENCY = {"港元": "HKD", "美元": "USD", "人民币": "CNY"}


def _hk_events(code: str) -> list[dict]:
    """港股分红。同花顺的代码是去掉前导零后补到 4 位（00700 -> HK0700）。"""
    short = str(int(code)).zfill(4)
    headers = {"User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                             "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/89.0 Safari/537.36"}
    html = http_get(_THS_HK_URL.format(code=short), headers)
    events = []
    for row_html in _THS_HK_ROW.findall(html):
        cells = [_THS_TAG.sub("", cell).strip() for cell in _THS_HK_CELL.findall(row_html)]
        # 列：公告日期 | 方案 | 除净日 | 派息日 | 过户起 | 过户止 | 类型 | 进度 | 以股代息
        if len(cells) != 9 or cells[7] != "实施完成":
            continue
        plan = _THS_PLAN.search(cells[1])
        ex_date = cells[2]
        if not plan or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", ex_date):
            continue
        events.append({
            "date": ex_date,
            "amount": float(plan.group(1)),
            "currency": _THS_CURRENCY[plan.group(2)],
        })
    return events


# ---------------------------------------------------------------- 港股 ETF 兜底：GlobalX 官网
# 同花顺未覆盖部分港股 ETF（GlobalX 系列，如 3416 国指备兑）。GlobalX 官网
# 基金页服务端渲染了完整派息历史：ul#dcal 的每条记录是 除息日/派息日/每股派息(HKD)。
# 基金列表页把代码映射到基金页 URL（"3416 HKD / 9416 USD" → hscei-covered-call-etf）。

_GLOBALX_FUNDLIST_URL = "https://www.globalxetfs.com.hk/fundlist/"
_GLOBALX_FUND_URL = "https://www.globalxetfs.com.hk/funds/{slug}/"
_GLOBALX_FUND_ITEM = re.compile(
    r'href="https://www\.globalxetfs\.com\.hk/funds/([\w-]+)/"\s*>'
    r"\s*<span>(.*?)</span>",
    re.S,
)
_GLOBALX_HKD_TICKER = re.compile(r"(\d{3,5})\s*HKD")
_GLOBALX_RECORD = re.compile(
    r'<li class="clearfix">\s*<span class="df">([^<]+)</span>\s*'
    r'<span class="df">([^<]+)</span>\s*<span>([\d.]+)</span>',
    re.S,
)
_globalx_slugs: dict[str, str | None] = {}
_globalx_slugs_lock = threading.Lock()
_globalx_loaded = False


def _load_globalx_map() -> None:
    """把 GlobalX 基金列表的港币代码 -> 基金页 slug 全部读进缓存。

    云服务器到官网偶发超时，失败重试两次；三次都失败抛错（调用方短缓存重试）。
    """
    global _globalx_loaded
    last_error: UpstreamError | None = None
    html = None
    for _ in range(3):
        try:
            html = http_get(_GLOBALX_FUNDLIST_URL, {"User-Agent": "Mozilla/5.0"})
            break
        except UpstreamError as error:
            last_error = error
            time.sleep(1)
    if html is None:
        raise last_error or UpstreamError("globalx fundlist fetch failed")
    with _globalx_slugs_lock:
        for match in _GLOBALX_FUND_ITEM.finditer(html):
            slug, tickers = match.group(1), match.group(2)
            for ticker in _GLOBALX_HKD_TICKER.findall(tickers):
                _globalx_slugs.setdefault(str(int(ticker)), slug)
        _globalx_loaded = True


def _globalx_slug(code: str) -> str | None:
    """代码归一化成无前导零（03416 -> 3416）后查映射，查不到返回 None。"""
    key = str(int(code))
    with _globalx_slugs_lock:
        if key in _globalx_slugs:
            return _globalx_slugs[key]
        loaded = _globalx_loaded
    if not loaded:
        _load_globalx_map()
    with _globalx_slugs_lock:
        if key not in _globalx_slugs:
            _globalx_slugs[key] = None  # 不在 GlobalX 列表里，不再重试
        return _globalx_slugs[key]


def _globalx_events(code: str) -> list[dict]:
    slug = _globalx_slug(code)
    if not slug:
        return []
    html = http_get(_GLOBALX_FUND_URL.format(slug=slug), {"User-Agent": "Mozilla/5.0"})
    events = []
    for match in _GLOBALX_RECORD.finditer(html):
        try:  # "30 November 2026" -> 2026-11-30
            ex_date = datetime.strptime(match.group(1).strip(), "%d %B %Y").strftime("%Y-%m-%d")
        except ValueError:
            continue
        events.append({"date": ex_date, "amount": float(match.group(3)), "currency": "HKD"})
    return events


# ---------------------------------------------------------------- 美股：东方财富 RPT_USF10_INFO_DIVIDEND

_EM_US_URL = "https://datacenter.eastmoney.com/securities/api/data/v1/get"
_US_PLAN = re.compile(r"每\s*1?\s*股派\s*([\d.]+)\s*(美元|港元|人民币)")
_US_SUFFIXES = ("O", "N", "A")  # O=纳斯达克 N=纽交所 A=美交所
_us_suffix: dict[str, str] = {}
_us_suffix_lock = threading.Lock()


def _us_events_one(code: str, suffix: str) -> list[dict]:
    url = _EM_US_URL + "?" + urllib.parse.urlencode({
        "reportName": "RPT_USF10_INFO_DIVIDEND",
        "columns": "SECURITY_CODE,EX_DIVIDEND_DATE,PLAN_EXPLAIN,ASSIGN_TYPE",
        "filter": f'(SECUCODE="{code}.{suffix}")',
        "pageNumber": "1",
        "pageSize": "100",
        "sortColumns": "EX_DIVIDEND_DATE",
        "sortTypes": "-1",
        "source": "SECURITIES",
        "client": "PC",
    })
    payload = http_get_json(url)
    if not payload.get("success") and payload.get("result") is None:
        raise UpstreamError(f"us dividend {code}.{suffix}: {payload.get('message')}")
    return ((payload.get("result") or {}).get("data")) or []


def _us_events(code: str) -> list[dict]:
    """美股分红。SECUCODE 要带交易所后缀（AAPL.O），不知道时逐个试。"""
    with _us_suffix_lock:
        known = _us_suffix.get(code)
    suffixes = (known,) if known else _US_SUFFIXES
    rows: list[dict] = []
    used_suffix = None
    for suffix in suffixes:
        try:
            rows = _us_events_one(code, suffix)
        except UpstreamError as error:
            log.warning("us dividend %s.%s failed: %s", code, suffix, error)
            continue
        if rows:
            used_suffix = suffix
            break
    if used_suffix:
        with _us_suffix_lock:
            _us_suffix[code] = used_suffix
    events = []
    for row in rows:
        if row.get("ASSIGN_TYPE") != "Cash":
            continue
        plan = _US_PLAN.search(str(row.get("PLAN_EXPLAIN") or ""))
        date = str(row.get("EX_DIVIDEND_DATE") or "")[:10]
        if not plan or not date:
            continue
        events.append({
            "date": date,
            "amount": float(plan.group(1)),
            "currency": {"美元": "USD", "港元": "HKD", "人民币": "CNY"}[plan.group(2)],
        })
    return events


# ---------------------------------------------------------------- 对外入口


def fetch_events(security_id: str) -> list[dict]:
    """取一个标的的全部分红事件（新到旧）。抓取失败返回空列表，分红是尽力而为的数据。"""
    cached = _cache_get(security_id)
    if cached is not None:
        return cached
    market, code = split_id(security_id)
    events: list[dict] = []
    try:
        if market in ("SH", "SZ", "BJ"):
            if market != "BJ" and _is_exchange_fund(market, code):
                events = _fund_events(code)
            else:
                events = _a_share_events(code)
        elif market == "OF":
            events = _fund_events(code)
        elif market == "HK":
            events = _hk_events(code)
            if not events:  # 同花顺没覆盖的港股 ETF，兜底 GlobalX 官网
                events = _globalx_events(code)
        elif market == "US":
            events = _us_events(code)
    except UpstreamError as error:
        log.warning("dividends %s failed: %s", security_id, error)
        _cache_put(security_id, [], FAILED_CACHE_SECONDS)  # 失败只短缓存，下次尽快重试
        return []
    except Exception as error:  # 页面结构变化等解析错误，不能因为分红拖垮行情
        log.warning("dividends %s parse failed: %s", security_id, error)
        _cache_put(security_id, [], FAILED_CACHE_SECONDS)
        return []
    events.sort(key=lambda e: e["date"], reverse=True)
    _cache_put(security_id, events)
    return events


def get_dividends(security_ids: list[str]) -> dict[str, list[dict]]:
    """批量取分红事件，返回 {标的 ID: [事件]}。没有分红或取不到的标的不在结果里。"""
    ids = security_ids[:_MAX_IDS_PER_BATCH]
    result: dict[str, list[dict]] = {}
    with ThreadPoolExecutor(max_workers=8) as pool:
        for security_id, events in zip(ids, pool.map(fetch_events, ids)):
            if events:
                result[security_id] = events
    return result


def _quote_local_date(quote: dict) -> str | None:
    """报价对应的市场当地日期（YYYY-MM-DD）。场外基金直接用净值日期。"""
    if quote.get("market") == "OF":
        return quote.get("date") or None
    moment = quote.get("time")
    if not moment:
        return None
    zone = _TZ_NEW_YORK if quote.get("market") == "US" else _TZ_CHINA
    return datetime.fromtimestamp(int(moment), tz=zone).strftime("%Y-%m-%d")


def mark_ex_dividend(quote: dict) -> dict:
    """报价当天除息、且该市场昨收没有扣掉分红时，把每股分红写进 quote["exDividend"]。

    A 股（SH/SZ/BJ）交易所公布的昨收在除息当天已扣除分红，价格跌涨幅度已
    是真实波动，不用补偿；港股、美股、场外基金的昨收是实际收盘价，需要补。
    分红币种与报价币种不一致时（如港股派美元）无法直接相加，跳过标记。
    """
    market = quote.get("market")
    if market in ("SH", "SZ", "BJ") or quote.get("priceType") == "moneyFund":
        return quote
    quote_date = _quote_local_date(quote)
    if not quote_date:
        return quote
    try:
        events = fetch_events(f"{market}.{quote['code']}")
    except Exception:  # 标记失败不影响报价本身
        return quote
    for event in events:
        if event["date"] == quote_date and event["currency"] == quote.get("currency"):
            quote["exDividend"] = event["amount"]
            break
    return quote
