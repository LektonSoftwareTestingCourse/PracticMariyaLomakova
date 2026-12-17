"""Измеряет нагрузку от Terminal Simulator в непрерывном режиме NORMAL на отдельном стенде."""

from collections import Counter
import json
import math
from pathlib import Path
import re
import subprocess
import sys
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen


TRANSACTIONS = 'application="gateway",method="POST",uri="UNKNOWN"'
HTTP_LOG = re.compile(
    r"load_http sent_ms=(\d+) elapsed_us=(\d+) terminal=(\S+) stan=(\d+) status=(\d+) outcome=(\S+)"
)
SKIP_LOG = re.compile(r"load_skip at_ms=(\d+) reason=(\S+)")


def request(base, path, *, data=None, params=None, timeout=10):
    url = base + path
    if params:
        url += "?" + urlencode(params)
    body = json.dumps(data).encode() if data is not None else None
    with urlopen(Request(url, data=body, headers={"Content-Type": "application/json"}), timeout=timeout) as response:
        payload = response.read()
        return json.loads(payload) if payload else None


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def key(row):
    return row["terminalId"], row["stan"]


def percentile(values, proportion):
    return sorted(values)[math.ceil(len(values) * proportion) - 1] if values else None


def prepare_cards(gateway, balance, size):
    cards = []
    for _ in range(size):
        card = request(gateway, "/api/cards", data={
            "bin": "400000",
            "cardholderName": "LOAD SMOKE",
            "currencyCode": "643",
            "initialBalance": balance,
            "dailyLimit": balance,
            "monthlyLimit": balance,
        })
        cards.append(card["pan"])
    active = request(gateway, "/api/cards", params={"status": "ACTIVE", "limit": size + 1})
    if {card["pan"] for card in active["cards"]} != set(cards) or len(set(cards)) != size:
        raise RuntimeError("The active card pool differs from the cards created for the measurement")


def recent_transactions(logger, limit=100, offset=0):
    return request(logger, "/api/transactions/search", params={"limit": limit, "offset": offset})["transactions"]


def observe_trace(logger, observations):
    rows = recent_transactions(logger)
    seen_ms = time.time_ns() // 1_000_000
    for row in rows:
        transaction_key = key(row)
        observations.setdefault(transaction_key, (seen_ms, row["rrn"]))


def collect_logs(compose, output):
    result = subprocess.run(compose + ["logs", "--no-color", "terminal-simulator"], check=True, text=True,
                            stdout=subprocess.PIPE)
    rows = []
    skipped = []
    for line in result.stdout.splitlines():
        match = HTTP_LOG.search(line)
        if match:
            sent_ms, elapsed_us, terminal_id, stan, status, outcome = match.groups()
            rows.append({"sent_ms": int(sent_ms), "elapsed_us": int(elapsed_us), "terminalId": terminal_id,
                         "stan": stan, "http_status": int(status), "outcome": outcome})
        match = SKIP_LOG.search(line)
        if match:
            skipped.append({"at_ms": int(match[1]), "reason": match[2]})
    rows.sort(key=lambda row: row["sent_ms"])
    with (output / "terminal-events.jsonl").open("w") as stream:
        for row in rows:
            stream.write(json.dumps(row) + "\n")
    write_json(output / "skipped.json", skipped)
    return rows, skipped


def prometheus_results(prometheus, start, end):
    duration = round(end - start)
    bucket_increase = f"sum by (le)(increase(http_server_requests_seconds_bucket{{{TRANSACTIONS}}}[{duration}s]))"
    count_increase = f"sum(increase(http_server_requests_seconds_count{{{TRANSACTIONS}}}[{duration}s]))"
    instant_queries = {f"gateway_p{n}_s": f"histogram_quantile({n / 100},{bucket_increase})" for n in (50, 95, 99)}
    instant_queries["gateway_transactions_estimate"] = count_increase
    queries = {
        "gateway_tps": f"sum(rate(http_server_requests_seconds_count{{{TRANSACTIONS}}}[30s]))",
        "gateway_p95_s": f"histogram_quantile(.95,sum by (le)(rate(http_server_requests_seconds_bucket{{{TRANSACTIONS}}}[30s])))",
        "process_cpu": "max by (application)(process_cpu_usage)",
        "pool_active": "sum by (application)(hikaricp_connections_active)",
        "pool_max": "sum by (application)(hikaricp_connections_max)",
        "pool_pending": "sum by (application)(hikaricp_connections_pending)",
        "rabbit_ready": "sum by (queue)(rabbitmq_queue_messages_ready)",
        "rabbit_unacked": "sum by (queue)(rabbitmq_queue_messages_unacked)",
        "rabbit_publish_rate": "sum by (queue)(rate(rabbitmq_queue_messages_published_total[30s]))",
        "rabbit_ack_rate": "sum(rate(rabbitmq_channel_messages_delivered_ack_total[30s]))",
    }
    instant = {}
    for name, query in instant_queries.items():
        result = request(prometheus, "/api/v1/query", params={"query": query, "time": end})["data"]["result"]
        instant[name] = float(result[0]["value"][1]) if result else None
        if instant[name] is not None and not math.isfinite(instant[name]):
            instant[name] = None
    series = {}
    for name, query in queries.items():
        series[name] = request(prometheus, "/api/v1/query_range",
                               params={"query": query, "start": start, "end": end + 30, "step": 15})["data"]["result"]
    return instant, series


def measure(output, tps, warmup, duration, compose):
    if not (1 <= tps <= 100 and 60 <= warmup <= 120 and duration >= 300 and tps * duration >= 500):
        raise SystemExit("Required: <=100 TPS, 60–120 s warmup, >=300 s and >=500 planned transactions")
    endpoints = dict(line.split() for line in (output / "endpoints.txt").read_text().splitlines())
    gateway, terminal = endpoints["gateway"], endpoints["terminal-simulator"]
    logger, prometheus = endpoints["transaction-logger"], endpoints["prometheus"]
    up = request(prometheus, "/api/v1/query", params={
        "query": 'up{job=~"gateway|switch|authorization|card-management|terminal-simulator|transaction-logger|rabbitmq"}'
    })["data"]["result"]
    if len(up) != 7 or any(row["value"][1] != "1" for row in up):
        raise RuntimeError("Prometheus must scrape all seven required targets before measurement")

    # В режиме NORMAL покупка может стоить 500 000 копеек. Запаса хватит, даже если все покупки придутся на одну карту.
    balance = (tps * (warmup + duration) + tps * 10) * 500_000 * 10
    prepare_cards(gateway, balance, size=50)
    # Даём стенду время обработать события создания карт перед прогревом.
    time.sleep(3)
    start_path = "/api/simulator/terminal/start-continuous"
    stop_path = "/api/simulator/terminal/stop"
    observations = {}
    observer_errors = []
    anchor_wall = time.time()
    anchor_clock = time.monotonic()
    request(terminal, start_path, data={"tps": tps, "transactionType": "NORMAL"})
    start_clock = time.monotonic() + warmup
    end_clock = start_clock + duration
    start = anchor_wall + (start_clock - anchor_clock)
    end = start + duration
    print(f"Warmup {warmup}s; measurement {duration}s at {tps} TPS, window {start:.3f}–{end:.3f}", flush=True)

    def poll_until(deadline):
        while time.monotonic() < deadline:
            try:
                observe_trace(logger, observations)
            except (OSError, ValueError) as error:
                observer_errors.append(type(error).__name__)
            time.sleep(max(0, min(2, deadline - time.monotonic())))

    try:
        # Начинаем опрос перед измерительной фазой, чтобы зафиксировать первые записи.
        time.sleep(max(0, start_clock - time.monotonic() - 2))
        poll_until(end_clock)
    finally:
        request(terminal, stop_path, data={}, timeout=60)
    poll_until(end_clock + 35)

    rows, skipped = collect_logs(compose, output)
    measured = [row for row in rows if start * 1000 <= row["sent_ms"] < end * 1000]
    skipped_count = sum(start * 1000 <= row["at_ms"] < end * 1000 for row in skipped)
    attempts = len(measured)
    if not attempts:
        raise RuntimeError("No matching continuous client events in the measurement window")
    counts = Counter(f'{row["http_status"]}/{row["outcome"]}' for row in measured)
    keys = {key(row) for row in measured}
    write_json(output / "logger-first-seen.json", [
        {"terminalId": terminal, "stan": stan, "seen_ms": seen, "rrn": rrn}
        for (terminal, stan), (seen, rrn) in observations.items() if (terminal, stan) in keys
    ])

    persisted = Counter()
    offset = 0
    while page := recent_transactions(logger, limit=500, offset=offset):
        persisted.update(key(row) for row in page if key(row) in keys)
        offset += len(page)
        if len(page) < 500:
            break

    lag = [observations[key(row)][0] - row["sent_ms"] for row in measured if key(row) in observations]
    instant, series = prometheus_results(prometheus, start, end)
    write_json(output / "prometheus-series.json", series)
    summary = {
        "start_unix_s": start, "end_unix_s": end, "warmup_s": warmup, "duration_s": duration,
        "target_tps": tps, "card_count": 50, "balance_and_limits_kopecks": balance,
        "sent": attempts, "unique_stan": len({row["stan"] for row in measured}), "tps": attempts / duration,
        "circuit_skipped": skipped_count, "responses": dict(counts),
        "error_rate_pct": 100 * (attempts - counts["200/00"]) / attempts,
        "client_ms": {f"p{n}": percentile([row["elapsed_us"] / 1000 for row in measured], n / 100)
                      for n in (50, 95, 99)},
        "logger_matches": sum(value == 1 for value in persisted.values()), "logger_observer_errors": observer_errors,
        "lag_samples": len(lag), "lag_p95_ms": percentile(lag, .95), "lag_max_ms": max(lag, default=None),
        **instant,
    }
    write_json(output / "summary.json", summary)
    print(json.dumps(summary, indent=2), flush=True)


if __name__ == "__main__":
    output, tps, warmup, duration, separator, *compose = sys.argv[1:]
    if separator != "--" or not compose:
        raise SystemExit("Expected Compose command after --")
    measure(Path(output), int(tps), int(warmup), int(duration), compose)
