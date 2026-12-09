#!/usr/bin/env python3
"""Summarise the relay's anonymous match telemetry (issue #372).

Usage: tools/summarise_stats.py PATH_TO_JSONL

Each line is one match: {"t": hour, "mode", "format", "length_sec", "stages",
"winner_weapon", "weapons": {id: {"damage", "hits", "kos"}}}. Prints per-weapon
damage per hit, win rate by weapon (matches won with it / completed matches it landed
a hit in), mode popularity and the average match length. A match the host
abandoned (#643) has "completed": false and "rounds_played" and no winner
weapon; a record without "completed" counts as completed. Completed and
abandoned matches are counted separately, and abandoned ones still count toward
damage and hits. An Online match (#1195) may carry "ping": per remote seat
{"avg", "p95", "max", "n", "felt", "host_leg"} in ms (-1 not measured); their
means are printed last, with how many seats fell in each connection-speed
bucket ("rtt_bucket", #1376: 0 under 30 ms, 1 30-60, 2 60-100, 3 100-150,
4 150-250, 5 250 and over, from the seat's average). A record may also carry "events" (#1271, host-only,
anonymous): "ctf" counters (Capture the Flag), "joins" counters (how Couch
phones joined) and "relay_ping" (relay phones' {"avg", "p95", "max", "n"}); an
"Events" section prints their totals. Older records have none. Bad lines are
skipped.
"""
import json
import math
import sys
from collections import Counter, defaultdict


def is_lobby(record):
    """Issue #1271: a lobby record ({"kind": "lobby", "events": {"joins": ...}}) is
    a Couch lobby whose phones joined but no match record carried; it has no weapons."""
    return isinstance(record, dict) and record.get("kind") == "lobby"


def load(path):
    records = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if isinstance(record, dict) and (isinstance(record.get("weapons"), dict) or is_lobby(record)):
                records.append(record)
    return records


def summarise(records):
    damage = defaultdict(float)
    hits = Counter()
    kos = Counter()
    appeared = Counter()
    appeared_completed = Counter()
    wins = Counter()
    modes = Counter()
    lengths = []
    for rec in records:
        modes[rec.get("mode") or "classic"] += 1
        if isinstance(rec.get("length_sec"), (int, float)):
            lengths.append(rec["length_sec"])
        for weapon, row in rec["weapons"].items():
            damage[weapon] += float(row.get("damage", 0))
            hits[weapon] += int(row.get("hits", 0))
            kos[weapon] += int(row.get("kos", 0))
            appeared[weapon] += 1
            if rec.get("completed") is not False:
                appeared_completed[weapon] += 1
        if rec.get("winner_weapon"):
            wins[rec["winner_weapon"]] += 1
    return damage, hits, kos, appeared, appeared_completed, wins, modes, lengths


def main(argv):
    if len(argv) != 2:
        print(__doc__)
        return 2
    everything = load(argv[1])
    records = [rec for rec in everything if not is_lobby(rec)]  # match stats ignore lobby records
    lobbies = len(everything) - len(records)
    if not everything:
        print("No records.")
        return 0
    if not records:
        print("No match records (%d lobby records)." % lobbies)
        print_events(everything, lobbies)
        return 0
    damage, hits, kos, appeared, appeared_completed, wins, modes, lengths = summarise(records)
    abandoned = sum(1 for rec in records if rec.get("completed") is False)
    print("Matches: %d (completed %d, abandoned %d)" % (len(records), len(records) - abandoned, abandoned))
    print("Average match length: %.0f s" % (sum(lengths) / len(lengths) if lengths else 0))
    print("\nWeapon        dmg/hit   hits    KOs  win rate (wins/matches)")
    for weapon in sorted(appeared, key=lambda w: -hits[w]):
        per_hit = damage[weapon] / hits[weapon] if hits[weapon] else 0.0
        rate = 100.0 * wins[weapon] / appeared_completed[weapon] if appeared_completed[weapon] else 0.0
        print("%-12s %8.1f %6d %6d  %5.1f%% (%d/%d)" % (weapon, per_hit, hits[weapon], kos[weapon], rate, wins[weapon], appeared_completed[weapon]))
    print("\nMode popularity")
    for mode, count in modes.most_common():
        print("%-18s %4d  %5.1f%%" % (mode, count, 100.0 * count / len(records)))
    print_ping(records)
    print_events(everything, lobbies)
    return 0


PING_FIELDS = ("avg", "p95", "max", "felt", "host_leg")


def ping_summary(records):
    """Issue #1195: the ping fields of each remote seat over every record with a
    "ping" list; -1 (not measured) values are left out. avg and p95 are means
    weighted by the seat's sample count "n" (an entry without a usable n counts
    once; the p95 mean is not a true pooled p95); max is the largest max; felt is
    an unweighted mean per seat; host_leg is one value per record (every seat of a
    record shares the host's leg), averaged over records. Returns
    (seats, {field: value or None})."""
    weighted = defaultdict(list)  # field -> [(value, weight)]
    plain = defaultdict(list)  # field -> [value]
    seats = 0
    for rec in records:
        entries = rec.get("ping")
        if not isinstance(entries, list):
            continue
        leg_seen = False
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            seats += 1
            weight = entry.get("n")
            if not isinstance(weight, (int, float)) or not math.isfinite(weight) or weight < 1:
                weight = 1
            for field in ("avg", "p95"):
                value = entry.get(field)
                if isinstance(value, (int, float)) and value >= 0:
                    weighted[field].append((value, weight))
            value = entry.get("max")
            if isinstance(value, (int, float)) and value >= 0:
                plain["max"].append(value)
            value = entry.get("felt")
            if isinstance(value, (int, float)) and value >= 0:
                plain["felt"].append(value)
            value = entry.get("host_leg")
            if not leg_seen and isinstance(value, (int, float)) and value >= 0:
                plain["host_leg"].append(value)
                leg_seen = True

    def combine(field):
        if field in ("avg", "p95"):
            pairs = weighted[field]
            return sum(v * w for v, w in pairs) / sum(w for _, w in pairs) if pairs else None
        values = plain[field]
        if not values:
            return None
        return max(values) if field == "max" else sum(values) / len(values)

    return seats, {f: combine(f) for f in PING_FIELDS}


# Issue #1376: the labels of the "rtt_bucket" values 0..5 (relay/Relay.gd
# STATS_RTT_BUCKET_COUNT, scripts/StatsSender.gd RTT_BUCKET_EDGES_MSEC).
RTT_BUCKET_EDGES_MSEC = (30, 60, 100, 150, 250)
RTT_BUCKET_LABELS = ("<30 ms", "30-60 ms", "60-100 ms", "100-150 ms", "150-250 ms", "250+ ms")


def rtt_bucket_counts(entries):
    """Issue #1376: how many ping `entries` (dicts) sit in each RTT bucket, as a
    list of len(RTT_BUCKET_LABELS) ints. An entry without a valid "rtt_bucket"
    (an older host) is bucketed from its "avg" with the same edges; one with
    neither a bucket nor a measured avg is not counted."""
    counts = [0] * len(RTT_BUCKET_LABELS)
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        bucket = entry.get("rtt_bucket")
        if not (isinstance(bucket, int) and not isinstance(bucket, bool) and 0 <= bucket < len(counts)):
            avg = entry.get("avg")
            if not isinstance(avg, (int, float)) or isinstance(avg, bool) or not math.isfinite(avg) or avg < 0:
                continue
            bucket = sum(1 for edge in RTT_BUCKET_EDGES_MSEC if avg >= edge)
        counts[bucket] += 1
    return counts


def format_rtt_buckets(counts):
    return ", ".join("%s %d" % (label, n) for label, n in zip(RTT_BUCKET_LABELS, counts))


def print_ping(records):
    seats, means = ping_summary(records)
    if not seats:
        return
    shown = ["%.0f" % means[f] if means[f] is not None else "-" for f in PING_FIELDS]
    print("\nOnline ping (remote seats): %d seats" % seats)
    print("avg (n-weighted) / p95 (n-weighted mean) / max (largest) / felt / host leg (ms): %s" % " / ".join(shown))
    counts = rtt_bucket_counts([e for rec in records if isinstance(rec.get("ping"), list) for e in rec["ping"]])
    if any(counts):
        print("Connection speed (average round trip, seats): %s" % format_rtt_buckets(counts))


# The counter names the relay stores (relay/Relay.gd STATS_CTF_KEYS / STATS_JOIN_KEYS);
# this list is the one place the summary needs them. drops_in_own_base can include
# normal play; carried_in_base_at_end is the stronger #1269 signal. carrier_in_base_during_pause
# is kept for old records: #1269 fixed it, so new records always carry 0.
CTF_KEYS = ("captures", "takes", "drops", "drops_in_own_base", "void_returns", "timed_returns",
            "carrier_in_base_during_pause", "carried_in_base_at_end")
JOIN_KEYS = ("lan", "relay", "help", "nudge", "internet", "firewall", "firewall_fixed")


def _count(value):
    return int(value) if isinstance(value, (int, float)) and math.isfinite(value) and value > 0 else 0


def events_summary(records):
    """Issue #1271: totals of the optional "events" object over `records`.
    Returns {"ctf_records", "ctf": {key: total}, "join_records", "joins":
    {key: total}, "relay": (seats, {avg, p95, max}), "relay_buckets": [count per
    RTT bucket, #1376]}. Records without events
    (older hosts, quiet matches) are skipped."""
    ctf = Counter()
    joins = Counter()
    ctf_records = 0
    join_records = 0
    lobby_records = 0
    relay_records = []
    for rec in records:
        events = rec.get("events")
        if rec.get("mode") == "capture_the_flag" or (isinstance(events, dict) and isinstance(events.get("ctf"), dict)):
            ctf_records += 1 # every Capture the Flag match, whatever its counters say
        if not isinstance(events, dict):
            continue
        if isinstance(events.get("ctf"), dict):
            for key in CTF_KEYS:
                ctf[key] += _count(events["ctf"].get(key))
        if isinstance(events.get("joins"), dict):
            counts = {key: _count(events["joins"].get(key)) for key in JOIN_KEYS}
            if any(counts.values()):
                join_records += 1
                if is_lobby(rec):
                    lobby_records += 1
            joins.update(counts)
        if isinstance(events.get("relay_ping"), list):
            relay_records.append({"ping": [e for e in events["relay_ping"] if isinstance(e, dict)]})
    seats, means = ping_summary(relay_records)
    return {"ctf_records": ctf_records, "ctf": ctf, "join_records": join_records, "joins": joins,
            "lobby_records": lobby_records,
            "relay": (seats, means),
            "relay_buckets": rtt_bucket_counts([e for r in relay_records for e in r["ping"]])}


def print_events(records, lobbies=0):  # `lobbies`: every lobby record, active or not
    summary = events_summary(records)
    seats, means = summary["relay"]
    if not (summary["ctf_records"] or summary["join_records"] or seats):
        return
    print()
    print("Events (#1271)")
    if summary["ctf_records"]:
        totals = ", ".join("%s %d" % (key, summary["ctf"][key]) for key in CTF_KEYS)
        print("Capture the Flag (%d matches): %s" % (summary["ctf_records"], totals))
    if summary["join_records"]:
        totals = ", ".join("%s %d" % (key, summary["joins"][key]) for key in JOIN_KEYS)
        print("Couch joins (%d records with join activity, %d of them lobby-only): %s" % (summary["join_records"], summary["lobby_records"], totals))
    if lobbies and not summary["lobby_records"]:
        print("Lobby records: %d (none with join activity)" % lobbies)
    if seats:
        shown = ["%.0f" % means[f] if means[f] is not None else "-" for f in ("avg", "p95", "max")]
        print("Relay phone ping: %d phone-matches; avg (n-weighted) / p95 (mean) / max (ms): %s" % (seats, " / ".join(shown)))
        if any(summary["relay_buckets"]):
            print("Relay phone connection speed (average round trip): %s" % format_rtt_buckets(summary["relay_buckets"]))


if __name__ == "__main__":
    sys.exit(main(sys.argv))
