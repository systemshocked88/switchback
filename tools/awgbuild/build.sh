#!/bin/sh
# Builds the AmneziaWG programs for routers: amneziawg-go (official, pinned in go.mod/go.sum: v3.1.20261116,
# commit 08fe3d33bbb1) and awgset (tools/awgset), for mipsle, mips, arm, arm64. The binaries are not kept in git.
#
#   sh tools/awgbuild/build.sh            build, compare with lib/awg.sha256 (a mismatch: exit 1, nothing packed)
#   sh tools/awgbuild/build.sh --sums     build and write lib/awg.sha256 (a new amneziawg-go, a new awgset, a new Go)
#
# Out: tools/awgbuild/out/ARCH/{amneziawg-go,awgset} and app/installer/awg/switchback-awg-ARCH.tar.gz (inside:
# awg/ARCH/...). The Windows program embeds these archives (app/router.go) and uploads the router's one next to
# install.sh; they are also the release files for installing by hand (tar next to install.sh, then install/update).
# Needs Go $GO_VERSION (exactly: another Go gives other bytes and other sums) and the Go module proxy for the
# first download. Same Go + same sources = the same bytes (-trimpath, no build id, no VCS stamp, no cgo).
set -eu
GO_VERSION=go1.27.3
ARCHES="mipsle mips arm arm64"
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=$here/out
pack=$repo/app/installer/awg
sums=$repo/lib/awg.sha256

v=$(go env GOVERSION)
[ "$v" = "$GO_VERSION" ] || { echo "нужен Go $GO_VERSION, а стоит $v (другая версия даст другие суммы)" >&2; exit 1; }

export CGO_ENABLED=0 GOOS=linux GOMIPS=softfloat GOARM=5 GOFLAGS="-trimpath -buildvcs=false -mod=readonly"
LDF="-s -w -buildid="
for a in $ARCHES; do
  mkdir -p "$out/$a"
  (cd "$here" && GOARCH=$a go build -ldflags "$LDF" -o "$out/$a/amneziawg-go" github.com/amnezia-vpn/amneziawg-go/v3)
  (cd "$repo/tools/awgset" && GOARCH=$a go build -ldflags "$LDF" -o "$out/$a/awgset" .)
  echo "собрано: $a"
done

new=$(cd "$out" && for a in $ARCHES; do sha256sum "$a/amneziawg-go" "$a/awgset"; done | sed 's/ \*/  /')
if [ "${1:-}" = --sums ]; then
  printf '%s\n' "$new" > "$sums"; echo "записано: lib/awg.sha256"
elif [ "$new" != "$(cat "$sums")" ]; then
  echo "суммы не совпали с lib/awg.sha256 — архивы не собраны:" >&2
  printf '%s\n' "$new" | diff "$sums" - >&2 || true
  exit 1
fi

# archives: fixed order, owner and time, so the same programs give the same archive
mkdir -p "$pack" "$out/tree/awg"
for a in $ARCHES; do
  rm -rf "$out/tree/awg/$a"; mkdir -p "$out/tree/awg/$a"
  cp "$out/$a/amneziawg-go" "$out/$a/awgset" "$out/tree/awg/$a/"
  tar --sort=name --mtime=@1767225600 --owner=0 --group=0 --numeric-owner --mode=755 -cf - -C "$out/tree" "awg/$a" |
    gzip -9n > "$pack/switchback-awg-$a.tar.gz"
  echo "архив: app/installer/awg/switchback-awg-$a.tar.gz ($(wc -c < "$pack/switchback-awg-$a.tar.gz") байт)"
done
