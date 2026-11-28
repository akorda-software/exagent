"""Audit the independent journal and compute resource trends from minute samples."""

from collections import Counter, defaultdict
import json
from statistics import mean


WARMUP_MINUTES = 4
ROWS_PER_MINUTE = 3
MEMORY_BYTES_PER_MINUTE = 1024 * 1024
MIN_EPOCH_SAMPLES = 6
MIN_SAMPLE_COVERAGE = 0.8


def load_events(file, failures):
    entries = []
    if file.is_file():
        with file.open() as stream:
            for line, raw in enumerate(stream, 1):
                try:
                    entries.append(json.loads(raw))
                except json.JSONDecodeError:
                    failures.append(f"{file.name}:{line}: invalid JSON record")
    else:
        failures.append(f"Missing {file.name}")
    return entries


def audit(events, failures, seconds):
    by_type = defaultdict(list)
    grouped = defaultdict(lambda: defaultdict(list))
    for entry in events:
        kind = entry["event"]
        by_type[kind].append(entry)
        if "reference" in entry:
            grouped[entry["reference"]][kind].append(entry)

    kinds, faults, settled, skipped = Counter(), Counter(), Counter(), Counter()
    losses, duplicates, unexpected, issues = [], [], [], []
    effect_keys = {}
    for reference, run in sorted(grouped.items()):
        plans = run["planned"]
        decision = plans[0]["decision"] if len(plans) == 1 else None
        reviewed = len(run["reviewed"]) == 1 and run["reviewed"][0]["decision"] == decision
        delivered = len(run["effect"])
        entered = len(run["entered"])
        if len(plans) != 1:
            issues.append(f"{reference}: {len(plans)} plans")
        else:
            plan = plans[0]
            kinds[plan["kind"]] += 1
            if plan["fault"] and len(run["fault"]) != 1:
                issues.append(f"{reference}: planned fault was not injected exactly once")
            for fault in run["fault"]:
                faults[f'{fault["fault"]}/{fault["gate"]}'] += 1
            if decision is not None and not reviewed:
                issues.append(f"{reference}: no confirmed review")
        markers = [entry for entry in run["uncertain"]
                   if entry["run_status"] == "uncertain" and entry["record_id"] and
                   entry["revision"] > 0 and entry["effect_id"] and entry["key"] and
                   any(call["key"] == entry["key"] and call["key"] for call in run["entered"])]
        if decision == "approve" and reviewed and delivered == 0:
            if markers and len(run["terminal"]) == 1 and run["terminal"][0]["status"] == "uncertain":
                skipped[plans[0]["kind"]] += 1
            else:
                losses.append(reference)
        if (delivered or entered) and decision != "approve":
            unexpected.append(reference)
        if delivered > 1 or entered > 1:
            duplicates.append(reference)
        for effect in run["effect"]:
            key = effect["key"]
            if not key or effect_keys.setdefault(key, reference) != reference:
                issues.append(f"{reference}: missing or shared effect key")
        if len(run["terminal"]) != 1:
            issues.append(f"{reference}: {len(run['terminal'])} terminal observations")
        elif len(plans) == 1:
            outcome = run["terminal"][0]["status"]
            settled[outcome] += 1
            if outcome == "completed" and len(run["erased"]) != 1:
                issues.append(f"{reference}: retention receipt missing")
            if outcome == "uncertain" and not markers:
                issues.append(f"{reference}: no matching persisted uncertainty")
        issues.extend(f"{reference}: {entry['error']}" for entry in run["issue"])

    if len(by_type["drained"]) != 1:
        failures.append("The workload did not acknowledge a complete drain")
    if seconds >= 1_200:
        # Four-second round robin admits 15 cases/minute, plus targeted faults.
        # 90% leaves startup/scheduling margin while disallowing a mostly idle run.
        for kind in ("chat", "review", "child", "job"):
            if kinds[kind] < seconds * 0.9 / 16:
                failures.append(f"Insufficient {kind} traffic: {kinds[kind]} cases")
        for fault in ("owner/before", "owner/after", "node/before", "node/after", "postgres/after"):
            if not faults[fault]:
                failures.append(f"Missing fault injection {fault}")
    for items, label in ((losses, "lost unmarked effects"), (duplicates, "duplicate deliveries"),
                         (unexpected, "unexpected deliveries"), (issues, "workload errors")):
        if items:
            failures.append(f"{len(items)} {label}: {', '.join(items[:8])}")
    return {"plans": dict(kinds), "faults": dict(faults), "terminal": dict(settled),
            "approvals": dict(Counter(e["decision"] for e in by_type["reviewed"])),
            "effects": len(by_type["effect"]), "retention_receipts": len(by_type["erased"]),
            "uncertain_writes": len(by_type["uncertain"]), "missing_marked_uncertain": dict(skipped),
            "unmarked_missing": losses, "duplicates": duplicates, "unexpected": unexpected,
            "issues": issues}


def slope(points):
    """Least-squares change per minute, using the actual sample times."""
    times, values = zip(*points)
    center_x, center_y = mean(times), mean(values)
    return sum((x - center_x) * (y - center_y) for x, y in points) / sum(
        (x - center_x) ** 2 for x in times
    )


def trend(points):
    values = [value for _, value in points]
    return {"samples": len(points), "first": values[0], "last": values[-1], "peak": max(values),
            "slope_per_minute": round(slope(points), 3)}


def resources(samples, failures, seconds):
    samples.sort(key=lambda sample: sample["minute"])
    seen = {sample["minute"] for sample in samples}
    expected = set(range(seconds // 60 + 1))
    if seen != expected or len(seen) != len(samples):
        failures.append(f"Missing or repeated minute samples: {sorted(expected - seen)} missing")

    sql_rows, sql_bytes, sql_markers = defaultdict(list), defaultdict(list), defaultdict(list)
    epochs = defaultdict(lambda: defaultdict(list))
    sql_minutes, node_minutes = 0, Counter()
    tables_seen = set()
    for sample in samples:
        minute = sample["minute"]
        if minute < WARMUP_MINUTES:
            continue
        stamp = sample["elapsed_ms"] / 60_000
        for node in sample["nodes"]:
            slot, metrics = node["slot"], node["sample"]
            if "error" in metrics:
                continue
            node_minutes[slot] += 1
            if not 1 <= metrics["schedulers"] <= 6:
                failures.append(f"Node {node['node']} has {metrics['schedulers']} schedulers")
            series = epochs[(slot, node["node"], metrics["os_pid"])]
            for kind, amount in metrics["memory_bytes"].items():
                series[kind].append((stamp, amount))
            for kind in ("process_count", "ets_tables"):
                series[kind].append((stamp, metrics[kind]))

        sql = sample["sql"]
        if "error" in sql:
            continue
        sql_minutes += 1
        tables = sql["tables"]
        if tables_seen and tables_seen != set(tables):
            failures.append(f"SQL table set changed at minute {minute}")
        tables_seen = set(tables)
        for name, table in tables.items():
            sql_rows[name].append((stamp, table["rows"]))
            sql_bytes[name].append((stamp, table["bytes"]))
        for name in ("markers", "expired_markers", "pruned_jobs"):
            sql_markers[name].append((stamp, sql[name]))

    needed = max(MIN_EPOCH_SAMPLES, (seconds // 60 + 1 - WARMUP_MINUTES) * MIN_SAMPLE_COVERAGE)
    if sql_minutes < needed:
        failures.append(f"SQL coverage {sql_minutes} usable minutes, required at least {needed:g}")
    sql = {}
    for name, points in sorted(sql_rows.items()):
        if len(points) >= MIN_EPOCH_SAMPLES:
            rows = trend(points)
            sql[name] = {"rows": rows, "bytes": trend(sql_bytes[name])}
            if rows["slope_per_minute"] > ROWS_PER_MINUTE:
                failures.append(f"{name}: {rows['slope_per_minute']} rows/min > {ROWS_PER_MINUTE}")

    memory, checked_slots = [], set()
    for (slot, node, pid), kinds in sorted(epochs.items()):
        if len(kinds["total"]) < MIN_EPOCH_SAMPLES:
            continue
        checked_slots.add(slot)
        metrics = {kind: trend(points) for kind, points in sorted(kinds.items())}
        memory.append({"slot": slot, "node": node, "os_pid": pid, "metrics": metrics})
        for memory_type in ("total", "processes", "binary", "ets"):
            change = metrics[memory_type]["slope_per_minute"]
            if change > MEMORY_BYTES_PER_MINUTE:
                failures.append(f"{node} {memory_type}: {change:g} bytes/min > {MEMORY_BYTES_PER_MINUTE}")
    for slot in range(3):
        if node_minutes[slot] < needed:
            failures.append(f"Node slot {slot}: {node_minutes[slot]} usable minutes, required {needed:g}")
        if slot not in checked_slots:
            failures.append(f"Node slot {slot} has no uninterrupted {MIN_EPOCH_SAMPLES}-sample epoch")
    return {"sample_minutes": sorted(seen), "sql_usable_minutes": sql_minutes,
            "node_usable_minutes": dict(node_minutes), "sql": sql, "memory_epochs": memory,
            "sql_retention": {name: trend(points) for name, points in sql_markers.items()
                              if len(points) >= MIN_EPOCH_SAMPLES},
            "limits": {"warmup_minutes": WARMUP_MINUTES, "rows_per_minute": ROWS_PER_MINUTE,
                       "memory_bytes_per_minute": MEMORY_BYTES_PER_MINUTE}}


def report(directory, metadata):
    failures = []
    if metadata["execution_error"]:
        failures.append(metadata["execution_error"])
    events = load_events(directory / "effects.ndjson", failures)
    samples = load_events(directory / "samples.ndjson", failures)
    summary = {
        **metadata,
        "ledger": audit(events, failures, metadata["seconds"]),
        "resources": resources(samples, failures, metadata["seconds"]),
        "passed": not failures,
        "failures": failures,
    }
    tmp = directory / ".summary.json.tmp"
    tmp.write_text(json.dumps(summary, indent=2) + "\n")
    tmp.replace(directory / "summary.json")
    return summary
