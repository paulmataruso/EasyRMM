#!/bin/sh
# ADR-0061 proof: one whole move (add a name, steps 1, 2, 4, 5) against a local server, Pebble and an agent in a container.
# Not part of CI. Needs docker, psql, python3 with requests, openssl, and a PostgreSQL superuser on PROOF_PG_PORT (make test-db).
# First: sh pebble.sh (Pebble and its mock DNS). Then: sh run.sh, then python3 e_steps.py remote|redirect|remove.
# Everything it writes goes to PROOF_DIR (default: ./work).
cd "$(dirname "$0")" || exit 1
sh restart.sh 2>&1 | tail -3
sleep 25
python3 c_add.py 2>&1 | tail -3
python3 d_reach.py 2>&1 | tail -4
python3 e_steps.py start 2>&1 | tail -4
echo ALLDONE
