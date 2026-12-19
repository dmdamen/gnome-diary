#!/usr/bin/env bash
# Development helper. Rust, GTK and every other tool run in a podman
# container, so nothing needs installing on this machine.
#
#   ./dev.sh image        build the development image (localhost/gnome-diary-dev)
#   ./dev.sh test         fmt + clippy + all tests with the 95% coverage gate
#                         (HTML report in target/llvm-cov/html)
#   ./dev.sh quick [args] cargo test without coverage, for fast red/green loops
#   ./dev.sh mutants [FILE...]  mutation-test the workspace (or just FILE...):
#                         every surviving mutant is code no test guards
#   ./dev.sh mutants --diff     the same, for the lines changed since HEAD
#   ./dev.sh check        test + mutants --diff (run before every commit)
#   ./dev.sh run          start the app on this Wayland session
#                         (throwaway home in ~/.cache/gnome-diary-dev/home)
#   ./dev.sh run-local    build in the container, run the app natively on this machine
#                         (your real diary data)
#   ./dev.sh screenshots  render the main pages to target/screenshots/*.png (--dark)
#   ./dev.sh cargo ...    any cargo command inside the container
#   ./dev.sh shell        interactive shell in the container
#   ./dev.sh install      build and install natively in ~/.local (touches the host)
#   ./dev.sh uninstall    remove what install put in ~/.local (keeps your diary)
set -euo pipefail
cd "$(dirname "$0")"

IMAGE=${IMAGE:-localhost/gnome-diary-dev}
APP_ID=io.github.dmdamen.Diary
COVERAGE_MIN=${COVERAGE_MIN:-95}

# in_container [podman options --] command...
in_container() {
  local opts=()
  while [[ $# -gt 0 && $1 != -- ]]; do opts+=("$1"); shift; done
  [[ ${1:-} == -- ]] && shift
  podman image exists "$IMAGE" || podman build -t "$IMAGE" -f container/Containerfile container
  # The memory cap stops a test that allocates without end (a mutant that
  # breaks a loop, say) from taking the whole machine down with it.
  podman run --rm --userns=keep-id --security-opt label=disable --memory 8g --memory-swap 8g \
    -v "$PWD":/src -v gnome-diary-cargo:/cargo -w /src \
    -e CARGO_TERM_COLOR=always "${opts[@]}" "$IMAGE" "$@"
}

# Commands run with a headless Wayland compositor, for the GTK tests.
HEADLESS='
  export XDG_RUNTIME_DIR=$(mktemp -d) WAYLAND_DISPLAY=wayland-test GDK_BACKEND=wayland
  export XDG_CACHE_HOME=/tmp/cache
  export GSETTINGS_BACKEND=memory GTK_A11Y=none NO_AT_BRIDGE=1 GSK_RENDERER=cairo LIBGL_ALWAYS_SOFTWARE=1
  weston --backend=headless --socket=wayland-test --idle-time=0 >/tmp/weston.log 2>&1 &
  for _ in $(seq 50); do [[ -S $XDG_RUNTIME_DIR/wayland-test ]] && break; sleep 0.1; done
'

test_gate() {
  in_container -- bash -euc "$HEADLESS
      cargo fmt --all --check
      cargo clippy --workspace --all-targets -- -D warnings
      cargo llvm-cov --workspace --html --ignore-filename-regex 'crates/diary/src/main.rs'
      cargo llvm-cov report --summary-only --ignore-filename-regex 'crates/diary/src/main.rs' \
        --fail-under-lines $COVERAGE_MIN"
}

# cargo-mutants breaks the code one small change at a time and fails if the
# tests still pass. Results land in target/mutants.out. A timeout is a planted
# bug that made a test hang: the tests did not pass, so it counts as caught
# (cargo-mutants exits 3 when timeouts were the only trouble).
mutants() {
  local args=()
  if [[ ${1:-} == --diff ]]; then
    mkdir -p target
    { git diff HEAD -- crates
      git ls-files --others --exclude-standard -- crates | while read -r f; do
        git diff --no-index /dev/null "$f" || true
      done; } > target/mutants.diff
    if [[ ! -s target/mutants.diff ]]; then
      echo "mutants: no changes under crates/ since HEAD"
      return
    fi
    args=(--in-diff target/mutants.diff)
  else
    for f in "$@"; do args+=(--file "$f"); done
  fi
  local status=0
  in_container -- bash -euc "$HEADLESS cargo mutants --workspace --output target --no-shuffle \"\$@\"" \
    bash "${args[@]}" || status=$?
  [[ $status == 3 ]] && return 0
  return "$status"
}

case ${1:-} in
  image)
    podman build -t "$IMAGE" -f container/Containerfile container
    ;;
  test)
    test_gate
    ;;
  mutants)
    shift
    mutants "$@"
    ;;
  check)
    test_gate
    mutants --diff
    ;;
  quick)
    shift
    in_container -- bash -euc "$HEADLESS cargo test --workspace \"\$@\"" bash "$@"
    ;;
  screenshots)
    shift
    in_container -- bash -euc "$HEADLESS cargo run -q -p diary --example screenshots -- \"\$@\"" bash "$@"
    ;;
  cargo)
    shift
    in_container -- cargo "$@"
    ;;
  shell)
    in_container -it -- bash
    ;;
  run-local)
    # Built in the container (Fedora 45 like this machine), run natively on the
    # host: real GPU, session bus, keyring and your own settings and data.
    shift
    in_container -- cargo build --release -p diary
    exec target/release/diary "$@"
    ;;
  run)
    home=$HOME/.cache/gnome-diary-dev/home
    mkdir -p "$home"
    in_container -it -v "$home":/home/dev -e HOME=/home/dev \
      -v "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY":/tmp/xdg/"$WAYLAND_DISPLAY" \
      -e XDG_RUNTIME_DIR=/tmp/xdg -e WAYLAND_DISPLAY="$WAYLAND_DISPLAY" -e GDK_BACKEND=wayland \
      -e GSETTINGS_BACKEND=keyfile -- cargo run -p diary
    ;;
  install)
    # A native build: the container is Fedora 45 like this machine, so the
    # binary uses the GTK and libadwaita that are already installed here.
    in_container -- cargo build --release -p diary
    install -Dm755 target/release/diary "$HOME/.local/bin/diary"
    sed "s|^Exec=diary|Exec=$HOME/.local/bin/diary|" data/$APP_ID.desktop \
      | install -Dm644 /dev/stdin "$HOME/.local/share/applications/$APP_ID.desktop"
    install -Dm644 data/icons/$APP_ID.svg "$HOME/.local/share/icons/hicolor/scalable/apps/$APP_ID.svg"
    # GNOME Shell only rescans icon folders whose timestamp changed.
    touch "$HOME/.local/share/icons/hicolor" "$HOME/.local/share/icons/hicolor/scalable/apps"
    update-desktop-database "$HOME/.local/share/applications"
    echo "Installed ~/.local/bin/diary (find \"Diary\" in the app grid)"
    ;;
  uninstall)
    rm -f "$HOME/.local/bin/diary" "$HOME/.local/share/applications/$APP_ID.desktop" \
      "$HOME/.local/share/icons/hicolor/scalable/apps/$APP_ID.svg"
    touch -c "$HOME/.local/share/icons/hicolor" "$HOME/.local/share/icons/hicolor/scalable/apps"
    update-desktop-database "$HOME/.local/share/applications"
    echo "Removed Diary from ~/.local (your diary and settings are kept)"
    ;;
  *)
    sed -n '2,21p' "$0"
    exit 1
    ;;
esac
