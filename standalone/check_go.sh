#!/bin/sh
# Run from any directory using the host Go toolchain and local sources.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
export GOENV=off GOWORK=off GOTOOLCHAIN=local GOSUMDB=off GOVCS='*:off' GONOPROXY=none GOPROXY=off
unset GOFLAGS GOOS GOARCH
test -f "$root/standalone/go-runtime/checksums.json"
for module in u30air-webui standalone/u30ctl optional/mu300-ims-go; do
 (
  cd "$root/$module"
  case "$module" in
    standalone/u30ctl) export GOFLAGS=-mod=vendor ;;
    optional/*) export GOPROXY="file://$root/standalone/offline-deps/go" GOFLAGS=-mod=readonly ;;
    *) export GOFLAGS=-mod=readonly ;;
  esac
  go vet ./...
  go test -count=1 ./...
  if [ "$module" != standalone/u30ctl ]; then
    CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -buildvcs=false -trimpath -o /dev/null .
  fi
 )
done
