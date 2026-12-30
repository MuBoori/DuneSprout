"""Measure offline process startup, first declaration, and warm mixed lookup."""
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time

exe = Path(sys.argv[1]).resolve()
env = dict(os.environ, TZ="Pacific/Kiritimati", TZDIR="/nonexistent/framework-timezone-benchmark")


def invoke(mode):
    start = time.perf_counter_ns()
    result = subprocess.run([exe,mode],env=env,capture_output=True,text=True,check=True,timeout=10)
    assert not result.stderr
    return time.perf_counter_ns() - start,result.stdout.split()


startup = {"utc":[], "named":[]}
prepare = {"utc":[], "named":[]}
for mode in startup:
    invoke(mode)
for _ in range(25):
    for mode in startup:
        total,result = invoke(mode)
        startup[mode].append(total)
        prepare[mode].append(int(result[0]))

warm, words = [], []
for _ in range(5):
    _, result = invoke("warm")
    count, elapsed, allocated = map(int,result)
    warm.append(elapsed / count)
    words.append(allocated / count)
print(json.dumps({
    "startup_samples_per_mode":25,
    "median_process_startup_and_declaration_ms":{
        mode:round(statistics.median(values) / 1e6,3) for mode,values in startup.items()},
    "median_in_process_declaration_us":{
        mode:round(statistics.median(values) / 1e3,3) for mode,values in prepare.items()},
    "warm_samples":5,
    "warm_lookups_per_sample":1_000_000,
    "median_warm_lookup_ns":round(statistics.median(warm),2),
    "median_minor_words_per_lookup":round(statistics.median(words),2),
}, indent=2))
