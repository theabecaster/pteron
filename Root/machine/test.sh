#!/bin/sh
# One half of the tests, on a disposable machine, as root.
#   DISPOSABLE=yes test.sh hazards|tools <folder with pteron-root and stand_in>
set -eu
here=$(cd "$(dirname "$0")" && pwd)
sh "$here/prepare.sh" "$2"
case $1 in
hazards) "$2/stand_in" setup "$2/pteron-root"; "$2/stand_in" test;;
tools) sh "$here/tools.sh" "$2";;
esac
