"""Link a named-zone consumer using only the installed optional libraries."""
import argparse
from calendar import monthrange
from datetime import date, timedelta
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser()
parser.add_argument("--profile", choices=("dev", "release"), required=True)
args = parser.parse_args()
packages = ["framework-core", "framework-db", "framework-queue", "framework-schedule"]
options = ["--root", ".", "--profile", args.profile]
env = dict(os.environ)
env.pop("OCAMLPATH", None)
env.pop("DUNE_BUILD_DIR", None)
with tempfile.TemporaryDirectory(prefix="fw-schedule-named-install-") as directory:
    directory = Path(directory).resolve()
    stage = directory / "stage"
    subprocess.run(["dune","build",*options,*[f"{package}.install" for package in packages]],
                   cwd=root, env=env, check=True, timeout=180)
    subprocess.run(["dune","install",*options,"--prefix",stage,*packages],
                   cwd=root, env=env, check=True, timeout=30)
    app = directory / "consumer"
    app.mkdir()
    (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
    (app / "dune").write_text("""(executable
 (name main)
 (libraries framework-schedule framework-queue.declaration yojson))
""")
    test = (root / "test/schedule/test_zones.ml").read_text()
    (app / "main.ml").write_text(test)
    env.update(OCAMLPATH=str(stage / "lib"), TZ="Pacific/Kiritimati", TZDIR=str(directory / "absent"))
    command = ["dune","exec","--profile",args.profile,"./main.exe","--"]
    subprocess.run(command, cwd=app, env=env, check=True, timeout=30)
    # New York's 01:30 occurs twice on this date. Only the earlier UTC
    # minute is eligible even with an unrelated TZ and a missing TZDIR.
    result = subprocess.run([*command,"scan","America/New_York","1","30","29367540","240"],
                            cwd=app, env=env, capture_output=True, text=True, check=True, timeout=30)
    assert result.stdout.strip() == "29367690", result.stdout
    docdir = stage / "doc" / "framework-schedule"
    assert (docdir / "tzdata-LICENSE").read_bytes() == (root / "lib/schedule/tzdata-LICENSE").read_bytes()
    dates = subprocess.check_output([*command,"monthly-dates"], cwd=app, env=env, text=True, timeout=30)
    current, stop = date(2020, 1, 1), date(2038, 1, 1)
    epoch = date(1970, 1, 1)
    for line in dates.splitlines():
        minute, day, last = line.split()
        assert current < stop and int(minute) == (current - epoch).days * 1440
        assert int(day) == current.day
        assert last == str(current.day == monthrange(current.year, current.month)[1]).lower()
        current += timedelta(days=1)
    assert current == stop
    for version in (2,3,4):
        schema = f"schedule-catalog-v{version}.schema.json"
        assert (docdir / schema).read_bytes() == (root / "docs/schedule" / schema).read_bytes()
    print("Installed named-zone scheduler qualified independently of ambient timezone configuration.")
