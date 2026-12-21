#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Migrate, then serve.
set -eu
/app/bin/sukhi_matrix eval SukhiMatrix.Release.migrate
exec /app/bin/sukhi_matrix start
