#!/bin/sh
# Run the offline controls before checking live upstream data.
set -eu
python3 -B test/test_openssl_advisories.py
python3 -B test/test_postgresql_advisories.py
python3 -B scripts/openssl_advisories.py
python3 -B scripts/postgresql_advisories.py
