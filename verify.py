"""Независимая сверка сохранённых CSV с JSON-планами. Сервер не нужен."""
import csv
import json
import statistics
import sys
from pathlib import Path
from collections import defaultdict

ROOT = Path(__file__).resolve().parent


def read_rows(path):
    with path.open(encoding="utf-8", newline="") as stream:
        return list(csv.DictReader(stream))


def key(row):
    return int(row["n"]), row["scenario"], str(row["variant"])


def check(test, note):
    if not test:
        raise ValueError(note)


def verify(folder):
    data = json.loads((folder / "plans.json").read_text(encoding="utf-8"))
    env = json.loads((folder / "environment.json").read_text(encoding="utf-8"))
    check([x for x in data if x["type"] == "environment"] == [env], "Параметры запуска")
    repeats = int(env["repeats"])
    plans = [row for row in data if row["type"] == "run"]
    actual = {(key(x), int(x["series"])): x["plan"] for x in plans}
    raw = read_rows(folder / "raw.csv")
    check(len(actual) == len(raw) == len(plans) > 0, "Количество планов")
    groups = defaultdict(list)
    for row in raw:
        k, series = key(row), int(row["series"])
        plan = actual.pop((k, series))
        header = plan["Plan"]
        check(0 <= series <= repeats, f"Номер серии {k}")
        check(row["node"] == header["Node Type"], f"Узел {k}")
        for field, value in (
            ("execution_ms", plan["Execution Time"]),
            ("planning_ms", plan["Planning Time"]),
            ("result_rows", header["Actual Rows"]),
            ("hits", header.get("Shared Hit Blocks", 0)),
            ("reads", header.get("Shared Read Blocks", 0)),
            ("filter_removed", header.get("Rows Removed by Filter", 0)),
        ):
            check(float(row[field]) == value, f"{k}, серия {series}, поле {field}")
        if series:
            groups[k].append(float(row["execution_ms"]))
    summary = read_rows(folder / "summary.csv")
    check(len(groups) == len(summary) and len(raw) == len(groups)*(repeats+1),
          "Число серий или вариантов")
    check({key(r) for r in summary} == set(groups), "Состав сводки")
    for row in summary:
        k = key(row)
        values = groups[k]
        check(len(values) == repeats, f"Число измерений для {k}")
        q1, median, q3 = statistics.quantiles(values, n=4, method="inclusive")
        expected = min(values), q1, median, q3, max(values)
        names = ("min_ms", "q1_ms", "median_ms", "q3_ms", "max_ms")
        for field, number in zip(names, expected):
            check(round(number, 6) == float(row[field]), f"{k}, поле {field}")
    sizes = [r for r in data if r["type"] == "size"]
    csv_sizes = read_rows(folder / "storage.csv")
    check([{k: str(v) for k, v in row.items()} for row in sizes] == csv_sizes, "Размеры")
    n = max(k[0] for k in groups)
    left, right = [statistics.median(groups[n, "find", v]) for v in ("contacts", "tag")]
    print(f"{folder.name}   {len(raw)} планов, {len(groups)*repeats} замеров без прогрева")
    print(f"{n} строк   Расшифрование при отборе {left:.3f} мс   Поиск по HMAC {right:.3f} мс")


if __name__ == "__main__":
    folders = [Path(p) for p in sys.argv[1:]] or [ROOT / p for p in ("reference", "repeat_2", "repeat_3")]
    for folder in folders:
        try:
            verify(folder)
        except (OSError, KeyError, TypeError, ValueError) as error:
            sys.exit(f"Проверка не пройдена ({folder}): {error}")
    print("Сводки и исходные данные согласуются.")
