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


def interrupted_job(events, run):
    """Verify peer loss after the job wrote and before it received a final answer."""
    if any(len(run[event]) != 1 for event in ("planned", "bound", "reviewed", "entered", "effect")):
        return False
    plan, review, write = run["planned"][0], run["reviewed"][0], run["effect"][0]
    terminal = run["terminal"][0]
    model = terminal["open_model"]
    if (not isinstance(model, dict) or terminal["status"] != "uncertain" or run["erased"]
            or run["uncertain"] or plan["kind"] != "job" or plan["fault"]
            or plan["decision"] != "approve" or model.get("job_status") != "recovery_required"):
        return False
    if (not all(model.get(k) for k in ("id", "record_id", "run_id", "call_id", "effect_id", "key"))
            or model["id"] != run["bound"][0]["id"] or model["key"] != write["key"]
            or model["record_id"] != review.get("record_id") or model["run_id"] != review.get("run_id")
            or type(review.get("revision")) is not int or type(model.get("revision")) is not int
            or not 0 < review["revision"] < model["revision"]):
        return False
    # Check the whole journal for a late reply, including a retry with a new ID.
    replies = [row for row in events if row["event"] == "model_response"
               and row["run_id"] == model["run_id"]]
    if (len(replies) != 1 or replies[0]["call_id"] != model.get("first_call_id")
            or replies[0]["call_id"] == model["call_id"]):
        return False
    # Use journal order to avoid comparing clocks across peers.
    node = write.get("node")
    if not node or node != run["entered"][0].get("node"):
        return False
    start = events.index(write)
    if not events.index(replies[0]) < events.index(run["entered"][0]) < start:
        return False
    return any(row["event"] == "fault" and row["fault"] == "node" and row.get("node") == node
               and row.get("reference") and row["reference"] != plan["reference"]
               for row in events[start + 1:events.index(terminal)])


def audit(events, failures, seconds):
    by_type = defaultdict(list)
    grouped = defaultdict(lambda: defaultdict(list))
    issues = []
    responses, reconciled = {}, set()
    for entry in events:
        kind = entry["event"]
        by_type[kind].append(entry)
        if "reference" in entry:
            grouped[entry["reference"]][kind].append(entry)
        if kind in ("model_response", "model_reconciled"):
            key = (entry["run_id"], entry["call_id"])
            if not all(key) or not entry["digest"]:
                issues.append(f"{key}: incomplete model identity")
            if kind == "model_response":
                if key in responses:
                    issues.append(f"{key}: duplicate model response")
                responses[key] = entry["digest"]
            else:
                if (responses.get(key) != entry["digest"] or key in reconciled or
                        not entry["effect_id"] or not entry["record_id"] or entry["revision"] <= 0):
                    issues.append(f"{key}: unverified model reconciliation")
                reconciled.add(key)

    kinds, faults, settled, skipped = Counter(), Counter(), Counter(), Counter()
    losses, duplicates, unexpected = [], [], []
    effect_keys = {}
    records, runs, jobs = set(), set(), set()
    model_faults = Counter()
    open_job_models = []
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
            if len(run["fault"]) != int(bool(plan["fault"])) or any(
                (fault["fault"], fault["gate"]) != (plan["fault"], plan.get("gate"))
                for fault in run["fault"]
            ):
                issues.append(f"{reference}: planned fault was not injected exactly once")
            starts = run["started"]
            if (len(starts) != 1 or any(not isinstance(starts[0].get(k), str) or not starts[0][k]
                                        for k in ("record_id", "run_id"))
                    or starts[0]["record_id"] in records or starts[0]["run_id"] in runs):
                issues.append(f"{reference}: missing or duplicate initial record")
            else:
                start = starts[0]
                records.add(start["record_id"])
                runs.add(start["run_id"])
                if any(receipt["record_id"] != start["record_id"]
                       for receipt in run["model_reconciled"] + run["uncertain"]):
                    issues.append(f"{reference}: recovery for another record")
                if plan["kind"] == "job":
                    job_id = start.get("id")
                    if (not isinstance(job_id, str) or not job_id or job_id in jobs or len(run["bound"]) != 1
                            or run["bound"][0].get("id") != job_id):
                        issues.append(f"{reference}: missing or mismatched job admission")
                    else:
                        jobs.add(job_id)
                    if any((row.get("record_id"), row.get("run_id")) !=
                           (start["record_id"], start["run_id"]) for row in run["reviewed"]):
                        issues.append(f"{reference}: review for another job record")
            if plan.get("gate") == "model":
                model_faults[plan["kind"]] += 1
                parked = run["model_response"]
                if len(parked) != 1 or not any(
                    all(receipt[field] == parked[0][field] for field in ("run_id", "call_id", "digest"))
                    for receipt in run["model_reconciled"]
                ):
                    issues.append(f"{reference}: missing parked model reconciliation")
                if len(parked) == 1 and len(starts) == 1:
                    if parked[0]["run_id"] != starts[0].get("run_id"):
                        issues.append(f"{reference}: parked response for another run")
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
            if not any(call["key"] == key for call in run["entered"]):
                issues.append(f"{reference}: effect without matching invocation")
            if not key or effect_keys.setdefault(key, reference) != reference:
                issues.append(f"{reference}: missing or shared effect key")
        if len(run["terminal"]) != 1:
            issues.append(f"{reference}: {len(run['terminal'])} terminal observations")
        elif len(plans) == 1:
            outcome = run["terminal"][0]["status"]
            settled[outcome] += 1
            if outcome not in ("completed", "uncertain"):
                issues.append(f"{reference}: unexpected terminal state {outcome}")
            if outcome == "completed" and len(run["erased"]) != 1:
                issues.append(f"{reference}: retention receipt missing")
            if "open_model" in run["terminal"][0]:
                if interrupted_job(events, run):
                    open_job_models.append(reference)
                else:
                    issues.append(f"{reference}: unverified open job model")
            elif outcome == "uncertain" and not markers:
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
        if (model_faults != {"job": 1, "review": 1} or
                faults["node/model"] != 1 or faults["postgres/model"] != 1):
            failures.append("Expected one model interruption per host path and fault type")
    for items, label in ((losses, "lost unmarked effects"), (duplicates, "duplicate deliveries"),
                         (unexpected, "unexpected deliveries"), (issues, "workload errors")):
        if items:
            failures.append(f"{len(items)} {label}: {', '.join(items[:8])}")
    return {"plans": dict(kinds), "faults": dict(faults), "terminal": dict(settled),
            "started_conversations": len(runs) - len(jobs), "started_jobs": len(jobs),
            "model_responses": len(by_type["model_response"]), "model_reconciled": len(reconciled),
            "open_job_models": open_job_models,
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
