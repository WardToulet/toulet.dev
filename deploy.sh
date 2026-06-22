#!/usr/bin/env bash
set -e

zola build

cd public
git init
git config user.name "Ward Toulet"
git config user.email "ward@toulet.net"
git add .
git commit -m "deploy"
git push --force ssh://git@codeberg.org/wardtoulet/toulet.dev.git HEAD:pages
