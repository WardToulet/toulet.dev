#!/usr/bin/env bash
# Manual deploy — normally CI handles this on push to main.
set -e

git push git@github.com:WardToulet/toulet.dev.git HEAD:main
