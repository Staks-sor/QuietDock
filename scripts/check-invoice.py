# SPDX-License-Identifier: GPL-2.0-or-later
"""Validate a QuietDock response to the synthetic examples/invoice.png."""
from decimal import Decimal
import json
import sys

result = json.load(sys.stdin)
if not result.get("ok"):
    raise SystemExit(result.get("error", "Missing OCR response"))
print(result["engine"], result["languages"], result["duration_ms"], "ms")
print(result["text"])
rows = [line.split("\t") for line in result["text"].splitlines()]


def money(value):
    return Decimal(value.replace(",", "."))


expected = [
    ["57421", "Бумага А4", "10", "420,00", "4200,00"],
    ["68352", "Папка для бумаг", "12", "85,00", "1020,00"],
    ["92634", "Маркер синий", "5", "96,00", "480,00"],
]
if not any("4827" in row[0] and "29.12.2026" in row[-1] for row in rows if row):
    raise SystemExit("Incorrect invoice number or date")
total = Decimal(0)
for item in expected:
    if rows.count(item) != 1:
        raise SystemExit(f"Review row {item[0]}")
    parsed = rows[rows.index(item)]
    subtotal = money(parsed[4])
    if Decimal(parsed[2]) * money(parsed[3]) != subtotal:
        raise SystemExit(f"Incorrect subtotal for {item[0]}")
    total += subtotal
if total != 5700 or ["Итого к оплате", "5700,00 руб."] not in rows:
    raise SystemExit("Review total")
print("3/3 rows match, total", total)
