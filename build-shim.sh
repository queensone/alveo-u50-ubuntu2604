#!/usr/bin/env bash
# Builds the xrt name-compatibility shim. No root needed.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dpkg-deb --build --root-owner-group "$HERE/xrt-compat-shim" \
         "$HERE/xrt-compat-shim_2.21.75-1_amd64.deb"
echo "built: $HERE/xrt-compat-shim_2.21.75-1_amd64.deb"
echo
echo "Sanity-check the version constraints AMD's platform packages impose:"
for v in "1:2.21.75+dfsg-4" "2.21.75-1"; do
  printf '  %-18s ' "$v"
  dpkg --compare-versions "$v" lt 3 && echo "lt 3 -> TRUE  (usable)" \
                                    || echo "lt 3 -> FALSE (epoch breaks << 3)"
done
