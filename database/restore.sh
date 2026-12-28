#!/usr/bin/env bash
(
    set -euo pipefail
    cd /midi/database
    sha256sum --check SHA256SUMS
    psql -X -v ON_ERROR_STOP=1 --single-transaction -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f /midi/sql/midi.sql
    cat soundfont.dump.001 soundfont.dump.002 soundfont.dump.003 |
        pg_restore --single-transaction --exit-on-error --data-only --no-owner --no-privileges \
            -U "$POSTGRES_USER" -d "$POSTGRES_DB"
)
