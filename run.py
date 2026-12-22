#!/usr/bin/env python3
"""Шифрование столбцов PostgreSQL и измерение производительности pgcrypto."""
import argparse
import os
import secrets
import shutil
import subprocess
import sys
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["demo", "check", "quick", "bench"],
                        nargs="?", default="demo",
                        help="demo и check проверяют операции, quick и bench измеряют время")
    parser.add_argument("--step", action="store_true", help="паузы между таблицами замеров")
    opt = parser.parse_args()
    if opt.step and opt.mode not in ("bench", "quick"):
        parser.error("--step доступен для bench и quick")

    env = os.environ.copy()
    if sys.platform == "darwin":
        pg = "/Applications/Postgres.app/Contents/Versions/latest/bin"
        if os.path.isdir(pg):
            env["PATH"] = pg + os.pathsep + env.get("PATH", "")
        env.setdefault("PGHOST", "/tmp")
    env.setdefault("PGHOST", "localhost")
    if env["PGHOST"] not in ("localhost", "127.0.0.1", "::1", "/tmp",
                             "/var/run/postgresql", "/private/tmp"):
        sys.exit("Для опыта нужен локальный сервер. Проверьте PGHOST.")
    for key in ("PGHOSTADDR", "PGSERVICE", "PGDATABASE", "PGOPTIONS"):
        env.pop(key, None)
    env.update(PGCLIENTENCODING="UTF8", PGCONNECT_TIMEOUT="6", PGAPPNAME="course_pgcrypto")

    def exe(name, *args, **kw):
        prog = shutil.which(name, path=env["PATH"])
        if not prog:
            sys.exit(f"Не найден {name}. Проверьте установку PostgreSQL и PATH.")
        return subprocess.run([prog, *args], env=env, check=True, **kw)

    db = "course_crypto_" + secrets.token_hex(7)

    def sql(name, *args, **kw):
        return exe("psql", "-X", "-q", "-v", "ON_ERROR_STOP=1", "-P", "pager=off",
                   "-d", db, *args, "-f", str(Path("sql") / name), cwd=ROOT, **kw)

    data = None
    print(f"PostgreSQL  /  Временная база {db}", flush=True)
    exe("createdb", "--maintenance-db=postgres", "-T", "template0", "-E", "UTF8", db)
    try:
        if opt.mode in ("demo", "check"):
            sql("show.sql", "-v", "pause=" + ("true" if opt.mode == "demo" else "false"))
        else:
            started = datetime.now().strftime("%Y%m%d-%H%M%S")
            print("Выполняются замеры на сервере.", flush=True)
            data = sql("benchmark.sql", "-A", "-t", "-v",
                       "quick=" + ("true" if opt.mode == "quick" else "false"),
                       stdout=subprocess.PIPE, encoding="utf-8").stdout
    finally:
        exe("dropdb", "--maintenance-db=postgres", db)
        print("Временная база удалена.", flush=True)

    # На время просмотра результатов соединение и база больше не нужны.
    if data is not None:
        from report import save, show
        out = ROOT / "runs" / f"{started}-{opt.mode}"
        save(data, out)
        print(f"Результаты сохранены в {out.relative_to(ROOT)}/", flush=True)
        show(out, opt.step)


if __name__ == "__main__":
    try:
        run()
    except subprocess.CalledProcessError:
        sys.exit("Не удалось завершить запуск. См. сообщение PostgreSQL выше и README.md.")
    except (OSError, ValueError) as error:
        sys.exit(f"Ошибка запуска или обработки результатов: {error}")
    except KeyboardInterrupt:
        sys.exit("Запуск прерван.")
