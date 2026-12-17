#!/usr/bin/env python3
"""Continue Playing selection simulation (v2.72).

Mirrors GPHomeViewController: most recent lastPlayed among current
apps, Desktop included. Cases cover Glenda's report (Desktop used
today, Steam Big Picture yesterday) and regressions.
"""
from datetime import datetime, timedelta

NOW = datetime(2026, 12, 17, 15, 9)

def select(apps):
    dated = [(name, date) for name, date in apps if date is not None]
    if not dated:
        return None
    return max(dated, key=lambda item: item[1])[0]

cases = [
    # Glenda: Desktop many times today, Big Picture 5s yesterday.
    ([("Desktop", NOW - timedelta(minutes=5)),
      ("Steam Big Picture", NOW - timedelta(days=1)),
      ("Grand Theft Auto V Legacy", NOW - timedelta(days=3))], "Desktop"),
    # A game played after Desktop still wins.
    ([("Desktop", NOW - timedelta(hours=2)),
      ("Steam Big Picture", NOW - timedelta(minutes=1))], "Steam Big Picture"),
    # No recorded sessions -> no hero card.
    ([("Desktop", None), ("Steam Big Picture", None)], None),
    # Only Desktop recorded -> Desktop.
    ([("Desktop", NOW), ("Steam Big Picture", None)], "Desktop"),
    # Empty app list -> none.
    ([], None),
]

for apps, expected in cases:
    got = select(apps)
    assert got == expected, f"{apps}: got {got}, want {expected}"
    print(f"PASS {expected!r} from {[name for name, _ in apps]}")
print("All Continue Playing cases pass")
