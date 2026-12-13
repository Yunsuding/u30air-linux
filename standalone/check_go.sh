#!/bin/sh
# Test all Go modules and reproduce the two shipped Linux arm64 binaries offline.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
export GOENV=off GOWORK=off GOTOOLCHAIN=local GOSUMDB=off GOVCS='*:off' GONOPROXY=none GOPROXY=off
unset GOFLAGS GOOS GOARCH GOARM64 GOEXPERIMENT
version=$(go env GOVERSION)
if [ "$version" != go1.27.5 ]; then
  echo "Release verification requires go1.27.5 (found $version)" >&2
  exit 1
fi
test -f "$root/standalone/go-runtime/checksums.json"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Never let an existing module cache hide missing files in the offline proxy.
export GOMODCACHE="$tmp/mod"
for module in u30air-webui standalone/u30ctl optional/mu300-ims-go; do
 (
  cd "$root/$module"
  export GOFLAGS='-mod=readonly -modcacherw'
  case "$module" in
    standalone/u30ctl) export GOFLAGS=-mod=vendor ;;
    optional/mu300-ims-go)
      proxy="$root/standalone/offline-deps/go"
      # Windows Go needs a drive letter in file URLs when invoked via Git Bash.
      if command -v cygpath >/dev/null 2>&1; then
        proxy="/$(cygpath -am "$proxy")"
      fi
      export GOPROXY="file://$proxy"
      release="$root/standalone/device-runtime/opt-mu300/bin/mu300-ims-go" ;;
    u30air-webui) release="$root/standalone/go-runtime/u30air-panel" ;;
  esac
  go vet ./...
  go test -count=1 ./...
  if [ "$module" != standalone/u30ctl ]; then
    rebuilt="$tmp/${release##*/}"
    CGO_ENABLED=0 GOOS=linux GOARCH=arm64 GOARM64=v8.0 \
      go build -buildvcs=false -trimpath -ldflags='-s -w' -o "$rebuilt" .
    if ! cmp -s "$release" "$rebuilt"; then
      echo "$module differs from its release. Rebuild $release and update standalone/go-runtime/checksums.json." >&2
      sha256sum "$release" "$rebuilt" >&2
      exit 1
    fi
    echo "Verified $release against $module"
  fi
 )
done
