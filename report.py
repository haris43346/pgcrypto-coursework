"""Обработка EXPLAIN ANALYZE и просмотр результатов в терминале."""
import argparse
import csv
import json
import statistics
from collections import defaultdict
from pathlib import Path


def save(data, out):
    info = [json.loads(line) for line in data.splitlines() if line.strip()]
    meta = next(d for d in info if d["type"] == "environment")
    sizes = [d for d in info if d["type"] == "size"]
    rows = []
    groups = defaultdict(list)
    for d in info:
        if d["type"] != "run":
            continue
        plan = d["plan"]
        node = plan["Plan"]
        key = (d["n"], d["scenario"], d["variant"])
        ms = plan["Execution Time"]
        if d["series"] > 0:
            groups[key].append(ms)
        rows.append(dict(n=d["n"], series=d["series"], scenario=d["scenario"],
                         variant=d["variant"], execution_ms=ms,
                         planning_ms=plan["Planning Time"], node=node["Node Type"],
                         result_rows=node["Actual Rows"],
                         filter_removed=node.get("Rows Removed by Filter", 0),
                         hits=node.get("Shared Hit Blocks", 0),
                         reads=node.get("Shared Read Blocks", 0)))

    stats = []
    for (n, op, variant), values in groups.items():
        if len(values) != meta["repeats"]:
            raise ValueError(f"Неполная серия {n}, {op}, {variant}")
        q1, median, q3 = statistics.quantiles(values, n=4, method="inclusive")
        stats.append(dict(n=n, scenario=op, variant=variant, median_ms=median,
                          q1_ms=round(q1, 6), q3_ms=round(q3, 6),
                          min_ms=min(values), max_ms=max(values)))

    out.mkdir(parents=True, exist_ok=False)
    for name, records in (("raw", rows), ("summary", stats), ("storage", sizes)):
        with (out / (name + ".csv")).open("w", encoding="utf-8", newline="") as stream:
            writer = csv.DictWriter(stream, fieldnames=records[0].keys())
            writer.writeheader()
            writer.writerows(records)
    for name, obj in (("plans", info), ("environment", meta)):
        (out / (name + ".json")).write_text(
            json.dumps(obj, ensure_ascii=False, indent=2), encoding="utf-8")


def number(value, digits=0):
    return f"{value:,.{digits}f}".replace(",", " ").replace(".", ",")


def table(headers, rows, text_first=False):
    data = [headers, *rows]
    widths = [max(map(len, col)) for col in zip(*data)]

    def line(row):
        return " | ".join(s.ljust(width) if i == 0 and text_first else s.rjust(width)
                          for i, (s, width) in enumerate(zip(row, widths)))

    print(line(headers))
    print("-+-".join("-" * w for w in widths))
    for row in data[1:]:
        print(line(row))


def show(folder, step=False):
    def read(name):
        with (folder / name).open(encoding="utf-8", newline="") as stream:
            return list(csv.DictReader(stream))

    env = json.loads((folder / "environment.json").read_text(encoding="utf-8"))
    stats = {(int(r["n"]), r["scenario"], r["variant"]): r for r in read("summary.csv")}
    sizes = {(int(r["n"]), r["variant"]): r for r in read("storage.csv")}
    counts = sorted({n for n, op, v in stats if op == "find"})
    n = max(counts)
    print(f"\n{env['version'].split(' (')[0].split(' on ')[0]}   pgcrypto {env['pgcrypto']}"
          f"   {env['time'][:19].replace('T', ' ')}")
    print(f"Серий после прогрева: {env['repeats']}. Время на сервере, без планирования.")

    def section(i, title):
        nonlocal step
        if step and i > 1:
            try:
                input(f"\nНажмите Enter для перехода к таблице {i}/5 ... ")
            except EOFError:
                step = False
        print(f"\n{i}/5  {title}\n")

    def median(count, op, variant):
        return float(stats[count, op, variant]["median_ms"])

    section(1, "Поиск одного адреса, медиана в мс")
    table(["Строк", "Открыто", "Просмотр", "Расшифрование", "HMAC"],
          [[number(k)] + [number(median(k, "find", v), 3)
                          for v in ("plain", "scan", "contacts", "tag")] for k in counts])
    print("\nПросмотр: полный проход по открытой таблице.")
    print("HMAC: отбор по метке с проверкой найденного адреса.")

    section(2, f"Чтение и запись, {number(n)} строк, медиана в мс")
    rows = []
    for op, label in (("public100", "100 строк без адреса"), ("point", "Карточка по id"),
                      ("read100", "100 строк с адресами"), ("insert100", "Вставка 100 строк"),
                      ("update100", "Замена 100 адресов")):
        plain, enc = (median(n, op, v) for v in ("plain", "contacts"))
        rows.append([label, number(plain, 3), number(enc, 3), number(enc - plain, 3)])
    table(["Операция", "Открыто", "pgcrypto", "Разница"], rows, text_first=True)

    def series(op, label):
        variants = sorted((v for k, s, v in stats if k == n and s == op), key=int)
        rows = []
        for v in variants:
            row = stats[n, op, v]
            rows.append([number(int(v))] + [number(float(row[field]), 3)
                         for field in ("median_ms", "min_ms", "max_ms")])
        table([label, "Медиана", "Минимум", "Максимум"], rows)

    section(3, f"Поиск по HMAC, {number(n)} строк, время в мс")
    series("matches", "Совпадений")
    print("\nСервер расшифровывает каждый найденный адрес для проверки.")

    section(4, "Шифрование 100 адресов при разных s2k-count, мс")
    series("s2k", "s2k-count")
    print("\nВ этом опыте сервер не записывает результат в таблицу.")

    section(5, f"Объём таблицы с индексами, {number(n)} строк, КиБ")
    rows = []
    for v, label in (("plain", "Открытые адреса"), ("bare", "Шифротекст"),
                     ("contacts", "Шифротекст и HMAC")):
        rows.append([label] + [number(int(sizes[n, v][key]) / 1024)
                     for key in ("heap", "indexes", "total")])
    table(["Хранение", "Данные", "Индексы", "Всего"], rows, text_first=True)
    print("\nВ итог входят также служебные структуры PostgreSQL.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="каталог с результатами запуска")
    parser.add_argument("--step", action="store_true", help="паузы между таблицами")
    args = parser.parse_args()
    try:
        print(f"Сохранённые результаты: {args.folder}")
        show(args.folder, args.step)
    except (OSError, KeyError, ValueError, TypeError) as error:
        parser.exit(1, f"Не удалось прочитать результаты: {error}\n")
    except KeyboardInterrupt:
        parser.exit(130, "\nПросмотр завершён.\n")
