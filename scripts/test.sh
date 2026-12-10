#!/bin/sh
# Run every *_spec.lua under a directory, one Neovim per file, in order, as
# plenary's PlenaryBustedDirectory does, but without its outer Neovim: a file
# fails only on its own exit status, which is printed (with the signal, if
# one killed it) so a failure CI shows can be told apart.
# usage: scripts/test.sh <nvim> <minimal_init> <dir>
nvim=$1 init=$2 dir=$3
export PLENARY_TEST_TIMEOUT=60000
failed=
for f in $(find "$dir" -name '*_spec.lua' | sort); do
  "$nvim" --headless --noplugin -u "$init" \
    -c "lua require('plenary.busted').run('$f')"
  code=$?
  if [ "$code" -ne 0 ]; then
    if [ "$code" -gt 128 ]; then
      echo "test.sh: $f: killed by signal $((code - 128))" >&2
    else
      echo "test.sh: $f: exit $code" >&2
    fi
    failed="$failed $f"
  fi
done
if [ -n "$failed" ]; then
  echo "test.sh: failed:$failed" >&2
  exit 1
fi
