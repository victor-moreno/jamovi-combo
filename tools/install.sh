#!/usr/bin/env bash
# Assembles combo/ from the submodules, then builds and installs it into
# jamovi desktop and/or a running jamovi Docker container.
#
#   bash tools/install.sh              both targets, whichever are available
#   bash tools/install.sh desktop
#   bash tools/install.sh docker [container]     (default container: jamovi)
#
# Uses whichever R `Rscript` resolves to (respecting ~/.Rprofile) for the
# desktop target -- it must match the R version jamovi.app itself bundles,
# or jmvcore segfaults on load. Pick the active R version with
# `rig default <version>` first if needed.
set -euo pipefail

TARGET="${1:-both}"
CONTAINER="${2:-jamovi}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERE="$ROOT/combo"

echo ">> assembling combo/ from submodules"
Rscript "$ROOT/tools/assemble.R"

MODULE="$(awk -F': *' '$1 == "Package" { print $2; exit }' "$HERE/DESCRIPTION")"
VERSION="$(awk -F': *' '$1 == "Version" { print $2; exit }' "$HERE/DESCRIPTION")"
ARTIFACT="$HERE/${MODULE}_${VERSION}.jmo"

# ── desktop ──────────────────────────────────────────────────────────────────
install_desktop() {
  local APP APP_R LOG MODDIR
  APP=/Applications/jamovi.app
  APP_R="$APP/Contents/Frameworks/R.framework/Versions/Current/Resources/bin/R"
  [ -x "$APP_R" ] || { echo "error: no R inside $APP" >&2; return 1; }

  echo ">> desktop: building $MODULE $VERSION with $(Rscript -e 'cat(R.version.string)')"
  cd "$HERE"

  LOG="$(mktemp)"
  Rscript -e 'jmvtools::install()' 2>&1 | tee "$LOG" | grep -vE '^\s*$' || true

  # jmvtools::install() can report errors on stdout while exiting successfully.
  # It can also claim installation succeeded after a SingletonLock failure.
  [ -f "$ARTIFACT" ] || {
    echo "error: jmvtools did not produce $ARTIFACT" >&2
    rm -f "$LOG"; return 1
  }
  if grep -q 'SingletonLock' "$LOG"; then
    echo
    echo "!! jamovi.app could not be driven (SingletonLock denied)."
    echo "!! The .jmo was still built. Install it by hand:"
    echo "!!   jamovi -> Modules -> Install from file -> $ARTIFACT"
    rm -f "$LOG"
    return 0
  fi
  if ! grep -q 'Module installed successfully' "$LOG"; then
    echo "error: jmvtools::install() did not install the module (see above)" >&2
    rm -f "$LOG"; return 1
  fi
  rm -f "$LOG"

  MODDIR="$HOME/Library/Application Support/jamovi/modules/$MODULE"
  if [ -d "$MODDIR" ]; then
    echo ">> desktop: installed at $MODDIR"
  else
    echo "!! desktop: install reported success but $MODDIR does not exist."
    echo "!! Install $ARTIFACT by hand (Modules -> Install from file)."
    return 1
  fi

  # jmc drops `addonFor` when compiling *.a.yaml into jamovi.yaml/jamovi-full.yaml
  # (confirmed bug, present in this machine's jmvtools too) -- without it, addon
  # analyses like jmvplus's Descriptives extension show up as their own
  # duplicate, broken menu entry instead of being merged into the analysis
  # they extend. Patch it back into the installed module and the .jmo.
  python3 "$ROOT/tools/fix-addon-menu.py" "$HERE/jamovi" "$MODDIR" "$ARTIFACT" "$MODULE"
}

# ── docker ───────────────────────────────────────────────────────────────────
# jamovi's own route (jamovi >= 28.4), as in the jamovi-skill template: the
# jamovi compiler on this machine builds combo/ in a throwaway container off the
# running container's image and hands the .jmo to the server over its stdin,
# which installs it into $HOME/.jamovi/modules in the container. Nothing is
# added to the image. Needs here: docker, node, and a jamovi-src checkout at
# the image's version beside this repo (or JMC_COMPILER=/path/to/jamovi-compiler).
# The container must run upstream's docker-compose.yaml (stdin_open and
# --stdin-slave), and the Docker VM must see this repo read-write. To keep the
# module across 'down'/'up', mount a volume at /root/.jamovi (jamovi-skill's
# scripts/docker-setup.sh).
find_compiler() {
  local c
  for c in "${JMC_COMPILER:-}" "$ROOT/../jamovi-src/jamovi-compiler" "$ROOT/tools/jamovi-src/jamovi-compiler"; do
    [ -n "$c" ] && [ -f "$c/index.js" ] && [ -f "$c/docker.js" ] && { (cd "$c" && pwd); return 0; }
  done
  return 1
}

install_docker() {
  local JMC CHOME MDIR OLD NEW i TMP patched f
  if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
    echo "!! docker: container '$CONTAINER' is not running — skipping"
    return 0
  fi
  JMC="$(find_compiler)" || {
    echo "!! docker: no jamovi-compiler with docker support (jamovi >= 28.4) found." >&2
    echo "!! Clone jamovi/jamovi beside this repo as jamovi-src, or set JMC_COMPILER." >&2
    return 1; }
  command -v node >/dev/null || { echo "!! docker: node is needed on this machine" >&2; return 1; }
  if [ ! -d "$JMC/node_modules" ]; then
    echo ">> docker: installing the compiler's npm dependencies (once)"
    ( cd "$JMC" && npm install --no-audit --no-fund >/dev/null ) || return 1
  fi
  if [ "$(docker inspect -f '{{.Config.OpenStdin}}' "$CONTAINER")" != true ]; then
    echo "!! docker: '$CONTAINER' was not started with stdin open (--stdin-slave);" >&2
    echo "!! start it with jamovi-src's docker-compose.yaml" >&2
    return 1
  fi

  CHOME="$(docker exec "$CONTAINER" sh -c 'echo $HOME')"
  MDIR="$CHOME/.jamovi/modules/$MODULE"
  OLD="$(docker exec "$CONTAINER" sh -c "grep '^build-time' '$MDIR/jamovi.yaml' 2>/dev/null" || true)"

  echo ">> docker: building $MODULE $VERSION in $(docker inspect -f '{{.Config.Image}}' "$CONTAINER")"
  node "$JMC/index.js" --install "$HERE" --home "docker:$CONTAINER" || return 1
  rm -f "$HERE/.jmc-docker.jmo"   # the build container's artifact, already handed over

  # the server installs it asynchronously after reading its stdin
  NEW=""
  for i in $(seq 1 60); do
    NEW="$(docker exec "$CONTAINER" sh -c "grep '^build-time' '$MDIR/jamovi.yaml' 2>/dev/null" || true)"
    [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] && break
    sleep 1
  done
  if [ -z "$NEW" ] || [ "$NEW" = "$OLD" ]; then
    echo "!! docker: jamovi has not installed the new $MODULE after 60 s (docker logs $CONTAINER)" >&2
    return 1
  fi

  echo ">> docker: fixing addonFor in the container's installed module (jmc drops it there too)"
  TMP="$(mktemp -d)"
  patched=0
  for f in jamovi.yaml jamovi-full.yaml; do
    if docker cp "$CONTAINER:$MDIR/$f" "$TMP/$f" >/dev/null 2>&1; then
      patched=1
    fi
  done
  if [ "$patched" = 1 ]; then
    python3 "$ROOT/tools/fix-addon-menu.py" "$HERE/jamovi" "$TMP" - "$MODULE"
    for f in jamovi.yaml jamovi-full.yaml; do
      [ -f "$TMP/$f" ] && docker cp "$TMP/$f" "$CONTAINER:$MDIR/$f" >/dev/null
    done
  fi
  rm -rf "$TMP"

  # the server read the module's yaml when it installed it; restart it so it
  # reads the patched one (the module itself is in $HOME/.jamovi, kept)
  echo ">> docker: restarting $CONTAINER to load the patched module"
  docker restart "$CONTAINER" >/dev/null
  if ! docker inspect -f '{{range .Mounts}}{{println .Destination}}{{end}}' "$CONTAINER" | grep -qx "$CHOME/.jamovi"; then
    echo "!! docker: $CHOME/.jamovi is not a volume: the module is lost when the container is"
    echo "!! recreated (down/up). See jamovi-skill's scripts/docker-setup.sh"
  fi
  echo ">> docker: installed $MODULE; open Descriptives to verify there is only one entry"
}

case "$TARGET" in
  desktop) install_desktop ;;
  docker)  install_docker ;;
  both)    install_desktop || true; echo; install_docker || true ;;
  *)       echo "usage: install.sh [desktop|docker|both] [container]" >&2; exit 1 ;;
esac
