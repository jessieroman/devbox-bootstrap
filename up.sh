#!/bin/sh
# Start or update the devbox with rootless Podman. Run it again to update.
# It installs Podman and the host command `devbox`, starts the Podman machine,
# logs in to the registry when needed, and runs the one-time setup. It needs no checkout:
# run the pinned one-liner in README.md.
# DEVBOX_FOLDERS (comma-separated host folders), DEVBOX_PORTS (comma-separated
# host ports, or none) and DEVBOX_CHROME (yes or no) skip the questions.
# DEVBOX_REGISTRY (image registry host) and DEVBOX_GIT_SSH (its Git SSH URL prefix)
# name the private server. This file is public, so it must never hold an address.
# DEVBOX_ADD_DIRS adds folders to the saved ones; `devbox add-dir` sets it.
# A rerun keeps the first answers; to change them, run `podman rm -f devbox`.
set -eu

say() { echo "devbox: $*" >&2; }
die() { say "$*"; exit 1; }
have_tty() { ( : </dev/tty ) 2>/dev/null; }

# Git Bash rewrites path-like arguments and hands podman.exe /c/... paths.
# Pass paths through untouched; win_path converts the files podman.exe reads.
export MSYS_NO_PATHCONV=1
win_path() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }

os=$(uname -s)
cfg=${XDG_CONFIG_HOME:-$HOME/.config}/devbox
auth_file=$HOME/.config/containers/auth.json

# 1. Podman. stdin carries this script when piped from curl, so no child
# process may read it: every command below gets </dev/null.
if ! command -v podman >/dev/null 2>&1; then
  say "installing Podman"
  case $os in
    Linux)
      command -v apt-get >/dev/null 2>&1 ||
        die "install Podman by hand (this script only knows apt-get), then run it again"
      as_root apt-get update -qq </dev/null
      as_root apt-get install -y podman uidmap </dev/null ;;
    Darwin)
      command -v brew >/dev/null 2>&1 ||
        die "install Homebrew (https://brew.sh), then run this command again"
      brew install podman </dev/null ;;
    MINGW* | MSYS* | CYGWIN*)
      winget install --id RedHat.Podman -e --silent \
        --accept-package-agreements --accept-source-agreements </dev/null ;;
    *) die "unsupported system: $os" ;;
  esac
  command -v podman >/dev/null 2>&1 ||
    die "Podman is installed. Open a new terminal and run this command again."
fi

# 2. On Windows and Mac, Podman runs in a Linux VM. A stopped VM looks like a
# failed pull, so start it (or create it on the first run) before anything else.
if ! podman info >/dev/null 2>&1 </dev/null; then
  [ "$os" != Linux ] || die "cannot reach Podman. Check: podman info"
  if [ -n "$(podman machine list -q </dev/null)" ]; then
    say "starting the Podman machine"
    podman machine start </dev/null
  else
    say "creating the Podman machine (first run only, a few minutes)"
    podman machine init --now </dev/null
  fi
  podman info >/dev/null 2>&1 </dev/null ||
    die "cannot reach Podman. Check: podman machine list"
fi

# The private server. A rerun reads it back from the running devbox's Git settings.
saved_env() {
  podman inspect devbox --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null </dev/null |
    sed -n "s|^$1||p"
}
registry=${DEVBOX_REGISTRY:-$(saved_env 'GIT_CONFIG_KEY_2=url\.https://' | sed 's|/\.insteadOf$||')}
if [ -z "$registry" ] && have_tty; then
  printf 'devbox: image registry host: ' >&2
  read -r registry </dev/tty || registry=
fi
[ -n "$registry" ] || die "set DEVBOX_REGISTRY to the image registry host, then run this again"
case $registry in *[!A-Za-z0-9.:-]*) die "not a registry host: $registry" ;; esac
git_ssh=${DEVBOX_GIT_SSH:-$(saved_env GIT_CONFIG_VALUE_2=)}
if [ -z "$git_ssh" ] && have_tty; then
  printf 'devbox: Git SSH URL prefix of that server [ssh://git@%s/]: ' "$registry" >&2
  read -r git_ssh </dev/tty || git_ssh=
fi
git_ssh=${git_ssh:-ssh://git@$registry/}
# The image is pinned by digest, so a replaced :latest never reaches the host
# (security review omp-rx74.5). devbox/renovate.js opens a PR for each new
# build; DEVBOX_IMAGE overrides the pin for a local test image.
img=${DEVBOX_IMAGE:-$registry/romanlabs/devbox:latest@sha256:9d1ed0eab055f4c1aa6a71c7472d53bba5714f6fe32051a7eb1efeaff27e5552}
case $img in *@sha256:*) ;; *) die "image must be pinned by digest (@sha256:...): $img" ;; esac

# 3. The image. A failed pull with no local copy means no registry login yet:
# use lab, a token in DEVBOX_REGISTRY_TOKEN, or ask for the token once.
# Podman reads the login back from ~/.config/containers/auth.json.
pull() {
  say "pulling $img (the first pull is about 3 GB and takes several minutes)"
  podman pull "$img" </dev/null >&2
}
login() {
  mkdir -p "$HOME/.config/containers"
  if command -v lab >/dev/null 2>&1; then
    lab login </dev/null
  elif [ -n "${DEVBOX_REGISTRY_TOKEN:-}" ]; then
    printf '%s' "$DEVBOX_REGISTRY_TOKEN" |
      podman login --authfile "$(win_path "$auth_file")" "$registry" -u devbox-ci --password-stdin
  elif have_tty; then
    say "paste the Gitea read:package token for devbox-ci (input is hidden)"
    podman login --authfile "$(win_path "$auth_file")" "$registry" -u devbox-ci </dev/tty
  else
    return 1
  fi
}
if ! pull && ! podman image exists "$img" </dev/null; then
  if ! login || ! pull; then
    die "cannot pull $img. Run: lab login   (or: podman login $registry -u devbox-ci)"
  fi
fi

# Answers from the first run, read back from the running devbox's labels.
label() {
  v=$(podman inspect devbox --format "{{index .Config.Labels \"$1\"}}" 2>/dev/null </dev/null) || v=
  [ "$v" != "<no value>" ] || v=
  printf '%s' "$v"
}

# 4. Host folders to share. Each folder appears at the same path inside, so
# `claude --resume` finds sessions by the same project path.
folders=$(label devbox.folders)
if [ -z "$folders" ]; then
  folders=${DEVBOX_FOLDERS:-}
  if [ -z "$folders" ] && have_tty; then
    printf 'devbox: host folders to share, comma-separated [~/git]: ' >&2
    read -r folders </dev/tty || folders=
  fi
  folders=${folders:-"$HOME/git"}
fi
folders=${folders}${DEVBOX_ADD_DIRS:+,$DEVBOX_ADD_DIRS}
set --
list=
workdir=
set -f
old_ifs=$IFS
IFS=,
for f in $folders; do
  f=${f#"${f%%[![:space:]]*}"}
  f=${f%"${f##*[![:space:]]}"}
  case $f in \~) f=$HOME ;; \~/*) f=$HOME/${f#\~/} ;; esac
  # Podman rejects two mounts at one destination, so compare spellings lexically.
  # A symlink and its target stay separate: they mount fine and keep same-path resume.
  while case $f in ?*/|*/.|*//*|*/./*) true ;; *) false ;; esac; do
    case $f in
      *//*) f=${f%%//*}/${f#*//} ;;
      */./*) f=${f%%/./*}/${f#*/./} ;;
      */.) f=${f%/.}; f=${f:-/} ;;
      *) f=${f%/} ;;
    esac
  done
  [ -n "$f" ] || continue
  case $f in /*) ;; *) die "shared folder must be an absolute path: $f" ;; esac
  case $f in *:*) die "shared folder path cannot hold a colon: $f" ;; esac
  case $f in */..|*/../*) die "shared folder path cannot hold '..': $f" ;; esac
  case $f in /home/ubuntu) die "shared folder collides with a fixed devbox mount: $f" ;; esac
  case ",$list," in *",$f,"*) continue ;; esac
  # Podman creates a missing mount source as root, so make it first.
  mkdir -p "$f" "$cfg"
  # A folder that holds or sits in the devbox config would let an agent replace the
  # edad state or the record signer keys. Compare real paths.
  fr=$(cd "$f" && pwd -P) || die "cannot resolve $f"
  cr=$(cd "$cfg" && pwd -P) || die "cannot resolve $cfg"
  case "${cr%/}/" in "${fr%/}"/*) die "shared folder $f holds the devbox config in $cr" ;; esac
  case "${fr%/}/" in "${cr%/}"/*) die "shared folder $f sits in the devbox config $cr" ;; esac
  if [ -z "$workdir" ]; then workdir=$f; fi
  if [ -z "$(find "$f" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
    say "shared folder is empty on host: $f"
  fi
  say "sharing host folder at the same absolute path inside devbox: $f"
  set -- "$@" -v "$f:$f"
  list=${list:+$list,}$f
done
IFS=$old_ifs
set +f
workdir=${workdir:-/home/ubuntu/git}

# 5. Host bridges, all off unless chosen (security review omp-rx74.2/.3).
# Each forwarded port reaches the same port on the host loopback, so the
# devbox sees host apps at 127.0.0.1:<port> and nothing else on the host.
ports=$(label devbox.ports)
if [ -z "$ports" ]; then
  ports=${DEVBOX_PORTS:-}
  if [ -z "$ports" ] && have_tty; then
    printf 'devbox: host ports to forward, comma-separated (Blender 9876, Ollama 11434) [none]: ' >&2
    read -r ports </dev/tty || ports=
  fi
  ports=${ports:-none}
fi
net=
if [ "$ports" != none ]; then
  set -f
  IFS=,
  for p in $ports; do
    p=${p#"${p%%[![:space:]]*}"}
    p=${p%"${p##*[![:space:]]}"}
    case $p in '' | *[!0-9]*) die "not a port number: $p" ;; esac
    net=${net:+$net,}-T,$p
  done
  IFS=$old_ifs
  set +f
fi

# The Chrome bridge lets the agent act in your signed-in Chrome tabs.
chrome=$(label devbox.chrome)
if [ -z "$chrome" ]; then
  chrome=${DEVBOX_CHROME:-}
  if [ -z "$chrome" ] && have_tty; then
    printf 'devbox: let the agent use Chrome on this host, in your signed-in tabs? [y/N]: ' >&2
    read -r chrome </dev/tty || chrome=
  fi
fi
case $chrome in [Yy]*) chrome=yes ;; *) chrome=no ;; esac
relay=
if [ "$chrome" = yes ]; then
  # Host Chrome reaches the relay through 127.0.0.1:9224 and the forwarder on 9225.
  set -- "$@" -p 127.0.0.1:9224:9225
  relay='devbox-relay-forward & '
else
  # Without the bridge, omp uses its own Chromium inside the devbox.
  set -- "$@" -e PI_BROWSER_RELAY=0
fi

# 6. Start. The devbox-home volume keeps logins, history and settings across
# updates; the image re-links its tools and re-applies its dotfiles on start.
say "Replacing the devbox container. Podman may take several minutes without output."
podman run -d --replace --pull=never --name devbox --hostname devbox \
  --init --restart unless-stopped \
  --userns keep-id:uid=1000,gid=1000 --user 1000:1000 \
  --security-opt label=disable \
  --network "pasta${net:+:$net}" \
  --workdir "$workdir" \
  --label "devbox.folders=$list" \
  --label "devbox.ports=$ports" \
  --label "devbox.chrome=$chrome" \
  -e DEVBOX_RUNTIME=podman \
  -e "DEVBOX_SHARED_FOLDERS=$list" \
  -e TERM=xterm-256color -e COLORTERM=truecolor \
  -e GIT_CONFIG_COUNT=4 \
  -e GIT_CONFIG_KEY_0=url.https://github.com/.insteadOf \
  -e GIT_CONFIG_VALUE_0=git@github.com: \
  -e GIT_CONFIG_KEY_1=credential.https://github.com.helper \
  -e 'GIT_CONFIG_VALUE_1=!gh auth git-credential' \
  -e "GIT_CONFIG_KEY_2=url.https://$registry/.insteadOf" \
  -e "GIT_CONFIG_VALUE_2=$git_ssh" \
  -e "GIT_CONFIG_KEY_3=credential.https://$registry.helper" \
  -e 'GIT_CONFIG_VALUE_3=!f() { echo username=x; echo password=$GITEA_TOKEN; }; f' \
  -v devbox-home:/home/ubuntu \
  "$@" \
  "$img" sh -c "${relay}exec sleep infinity" </dev/null >/dev/null
# Herdr restores its saved workspace from session.json.
say "Configuring Herdr"
podman exec devbox sh -c 'd=$HOME/.config/herdr
  [ -e "$d/config.toml" ] || { mkdir -p "$d"; printf "[terminal]\nnew_cwd = \"%s\"\n" "$1" >"$d/config.toml"; }
  grep -Eq "^\[ *ui *\. *toast *\]" "$d/config.toml" ||
    printf "\n[ui.toast]\ndelivery = \"herdr\"\n" >>"$d/config.toml"' sh "$workdir" </dev/null

# 7. The Chrome relay extension, copied from a new container of the image,
# never from the running devbox: agents can write there (omp-rx74.1).
if [ "$chrome" = yes ]; then
  say "Installing the Chrome relay extension"
  ext=$cfg/browser-relay-extension
  # podman cp keeps the image's read-only modes, so make the old copy writable first.
  [ ! -e "$ext" ] || chmod -R u+w "$ext"
  rm -rf "$ext"
  mkdir -p "$ext"
  if c=$(podman create "$img" </dev/null) &&
    podman cp "$c:/opt/devbox/browser-relay-extension/." "$(win_path "$ext")" </dev/null &&
    chmod -R u+w "$ext"; then
    say "Chrome bridge: in chrome://extensions, turn on Developer mode, then Load unpacked: $(win_path "$ext")"
  else
    say "could not copy the Chrome relay extension; run this command again later"
  fi
  [ -z "${c:-}" ] || podman rm -f "$c" </dev/null >/dev/null 2>&1 || true
fi

# 8. The devbox command: after this run, `devbox` alone opens herdr in the agent devbox.
bin=$HOME/.local/bin
mkdir -p "$bin"
# Write a new file and rename it over the old one: a running wrapper reads its file
# lazily, so an in-place rewrite makes `devbox update` resume inside the new text.
new=$bin/devbox.tmp.$$
printf '#!/bin/sh\nDEVBOX_IMG=%s\n' "$img" >"$new"
cat >>"$new" <<'DEVBOX'
# Open the devbox from the host. devbox/up.sh writes this file on every run.
set -eu
export MSYS_NO_PATHCONV=1
usage() {
  cat <<'HELP'
usage: devbox [command]
  (none)  open herdr in the isolated agent devbox, with its repositories
  agent   the same (agent setup asks for its keys again)
  shell   open zsh in the isolated agent devbox
  admin   open zsh in your personal devbox, with your keys and folders
  help    show this help (also -h, --help)
The commands below act on your personal devbox:
  update  install the newest devbox image, keeping your folders and logins
  add-dir share more host folders at the same paths (recreates the devbox, keeps its image)
  setup   run setup again (--reconfigure changes the answers; collie pairs a phone)
  status  show if the devbox runs, its image and its shared folders
  doctor  list config drift on the host and in the devbox (read-only, exit 1 on drift)
  edad    run edad outside the devbox, from the image code, with host-owned state
HELP
}
# Offer host values to setup. They travel on stdin, never in a command line, into one 0600
# file that devbox-setup reads and deletes. Nothing is written on the host.
seed_send() {
  {
    for k in user.name user.email; do
      v=$(git config --global --get "$k" </dev/null 2>/dev/null) || v=
      [ -z "$v" ] || printf '%s=%s\n' "$k" "$v"
    done
    t=$(gh auth token </dev/null 2>/dev/null) || t=
    [ -n "$t" ] || t=${GH_TOKEN:-}
    [ -z "$t" ] || printf 'GH_TOKEN=%s\n' "$t"
  } | podman exec -i devbox sh -c 'mkdir -p ~/.config/devbox; umask 077; cat >~/.config/devbox/seed' ||
    echo "devbox: could not send host values to setup. Answer the prompts by hand." >&2
}
up() {
  podman container exists devbox </dev/null ||
    { echo "devbox: no devbox container yet. Run: devbox update" >&2; exit 1; }
  [ "$(podman inspect devbox --format '{{.State.Running}}' </dev/null)" = true ] ||
    podman start devbox </dev/null >/dev/null
}
# Start the agent devbox: its own home volume, no host folder, no port, no owner login.
agent_up() {
  if podman container exists devbox-agent </dev/null; then
    # Podman drops the tag from ImageName when the image is pinned, so compare digests.
    have=$(podman inspect devbox-agent --format '{{.ImageName}}' </dev/null) || have=
    if [ "${have##*@}" = "${DEVBOX_IMG##*@}" ]; then
      [ "$(podman inspect devbox-agent --format '{{.State.Running}}' </dev/null)" = true ] ||
        podman start devbox-agent </dev/null >/dev/null
      return
    fi
  fi
  podman run -d --replace --pull=never --name devbox-agent --hostname devbox-agent \
    --init --restart unless-stopped \
    --userns keep-id:uid=1000,gid=1000 --user 1000:1000 \
    --cap-drop all --security-opt no-new-privileges --network pasta \
    -e DEVBOX_RUNTIME=podman -e PI_BROWSER_RELAY=0 \
    -e TERM=xterm-256color -e COLORTERM=truecolor \
    -v devbox-agent-home:/home/ubuntu \
    "$DEVBOX_IMG" sleep infinity </dev/null >/dev/null
}
# ask PROMPT: read one line from the terminal into $answer.
ask() {
  printf 'devbox agent: %s: ' "$1" >&2
  IFS= read -r answer </dev/tty || { echo "devbox: setup cancelled" >&2; exit 1; }
}
# Print one export line that a shell reads back literally.
export_line() { printf "export %s='%s'\n" "$1" "$(printf '%s' "$2" | sed "s/'/'\\\\''/g")"; }
# Ask for the agent's own keys. They travel on stdin, never in a command line.
agent_setup() {
  ask 'LITELLM_BASE_URL (ends in /v1)'
  url=$answer
  tty_state=$(stty -g </dev/tty)
  trap 'stty "$tty_state" </dev/tty' EXIT
  trap 'exit 130' INT TERM HUP
  stty -echo </dev/tty
  ask 'LITELLM_API_KEY (hidden)'
  key=$answer
  echo >&2
  ask 'GITEA_TOKEN of agent-bot (hidden, blank to skip)'
  token=$answer
  echo >&2
  stty "$tty_state" </dev/tty
  trap - EXIT INT TERM HUP
  [ -n "$url" ] && [ -n "$key" ] ||
    { echo "devbox: LITELLM_BASE_URL and LITELLM_API_KEY cannot be blank" >&2; exit 1; }
  {
    export_line LITELLM_BASE_URL "$url"
    export_line LITELLM_API_KEY "$key"
    export_line GITEA_TOKEN "$token"
  } | podman exec -i devbox-agent sh -c 'umask 077; d=/home/ubuntu/.config/devbox
    mkdir -p "$d" && cat >"$d/env.new" && mv -f "$d/env.new" "$d/env"' ||
    { echo "devbox: could not save the agent keys" >&2; exit 1; }
  # tea reads the token from its environment, never from a command line.
  # This file is public, so the server and the mail domain come from the image name.
  server=${DEVBOX_IMG%%/*}
  podman exec devbox-agent sh -c '. /home/ubuntu/.config/devbox/env
    git config --global user.name agent-bot &&
      git config --global user.email "agent-bot@$2" || exit 1
    tea logins delete gitea >/dev/null 2>&1
    [ -z "$GITEA_TOKEN" ] || GITEA_SERVER_URL=$1 GITEA_SERVER_TOKEN=$GITEA_TOKEN \
      tea logins add --name gitea --git-credentials' sh "https://$server" "${server#*.}" </dev/null ||
    { echo "devbox: the Gitea login failed. Run again: devbox agent setup" >&2; exit 1; }
}
# Runs inside devbox-agent. $1 is the only URL prefix that may be cloned from.
# Clone each missing repository that the bot can read. An existing folder only gets a fetch.
sync_script() {
  cat <<'SYNC'
set -u
state=$HOME/.local/state/devbox
mkdir -p "$state" "$HOME/git" || exit 1
exec >>"$state/repos.log" 2>&1
exec 9>"$state/repos.lock"
flock -n 9 || exit 0
[ ! -f "$HOME/.config/devbox/env" ] || . "$HOME/.config/devbox/env"
export GIT_TERMINAL_PROMPT=0
say() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
tab=$(printf '\t')
tmp=$state/clone
page=1
while :; do
  # tea api exits 0 on an HTTP error, so check the reply itself.
  json=$(tea api --login gitea "repos/search?limit=50&page=$page") &&
    count=$(printf %s "$json" | jq -e 'if .ok == true then .data | length else false end') ||
    { say "cannot list repositories: ${json-}"; exit 1; }
  [ "$count" -gt 0 ] || break
  printf %s "$json" |
    jq -r '.data[] | select(.fork == false and .permissions.pull == true)
      | [.full_name, .clone_url] | @tsv' |
    while IFS=$tab read -r name url; do
      # name is owner/repo: exactly one slash, and no part may climb or look like a flag.
      case $name in
        */*/* | .* | -* | */.* | */-* | *..* | *[!A-Za-z0-9._/-]*)
          say "skipped unsafe name: $name"; continue ;;
        ?*/?*) ;;
        *) say "skipped unsafe name: $name"; continue ;;
      esac
      dir=$HOME/git/$name
      if [ -e "$dir" ] || [ -L "$dir" ]; then
        [ ! -e "$dir/.git" ] || git -C "$dir" fetch -q --all </dev/null || say "fetch failed: $name"
        continue
      fi
      case $url in "$1"*) ;; *) say "skipped $name: clone URL is not on $1"; continue ;; esac
      # Clone beside the target, then rename: a partial clone never looks done.
      rm -rf "$tmp"
      mkdir -p "${dir%/*}" &&
        git clone -q -o gitea -- "$url" "$tmp" </dev/null && mv -T "$tmp" "$dir" ||
        say "clone failed: $name"
    done
  page=$((page + 1))
done
SYNC
}
# The first shared folder, from the label that up.sh sets.
folder() {
  f=$(podman inspect devbox --format '{{index .Config.Labels "devbox.folders"}}' </dev/null) || f=
  [ "$f" != "<no value>" ] || f=
  f=${f%%,*}
  printf '%s' "${f:-/home/ubuntu/git}"
}
case ${1-} in
  '' | agent)
    case $#:${2-} in
      0: | 1: | 2:setup) ;;
      *) echo "usage: devbox agent [setup]" >&2; exit 2 ;;
    esac
    agent_up
    if ! ( : </dev/tty ) 2>/dev/null; then
      echo "devbox: the agent devbox runs. In a terminal, run: devbox agent setup" >&2
      exit 0
    fi
    if [ "${2-}" = setup ] ||
      ! podman exec devbox-agent test -f /home/ubuntu/.config/devbox/env </dev/null; then
      agent_setup
    fi
    # Panes start in ~/git, and Herdr shows the EDAD notification only with toasts on.
    podman exec devbox-agent sh -c 'mkdir -p /home/ubuntu/git || exit 1
      d=/home/ubuntu/.config/herdr
      [ -e "$d/config.toml" ] || { mkdir -p "$d"; printf "[terminal]\nnew_cwd = \"/home/ubuntu/git\"\n" >"$d/config.toml"; }
      grep -Eq "^\[ *ui *\. *toast *\]" "$d/config.toml" ||
        printf "\n[ui.toast]\ndelivery = \"herdr\"\n" >>"$d/config.toml"' </dev/null
    podman exec -d devbox-agent sh -c "$(sync_script)" sync "https://${DEVBOX_IMG%%/*}/" </dev/null >/dev/null ||
      echo "devbox: the repository sync did not start" >&2
    exec podman exec -it -w /home/ubuntu/git devbox-agent herdr ;;
  admin)
    up
    printf '\033[1;97;41m ADMIN: your keys and folders \033[0m\n' >&2
    exec podman exec -it -w "$(folder)" devbox zsh ;;
  help | -h | --help) usage ;;
  update | add-dir)
    if [ "$1" = add-dir ]; then
      shift
      [ "$#" -gt 0 ] || { echo "usage: devbox add-dir PATH..." >&2; exit 2; }
      dirs=
      for d in "$@"; do
        [ -d "$d" ] || { echo "devbox: not a folder: $d" >&2; exit 1; }
        d=$(cd "$d" && pwd -P)
        case $d in *,*) echo "devbox: a comma in the path is not supported: $d" >&2; exit 1 ;; esac
        dirs=${dirs:+$dirs,}$d
      done
      DEVBOX_ADD_DIRS=$dirs
      # Keep the running image: add-dir changes the mounts, update changes the image.
      DEVBOX_IMAGE=$(podman inspect devbox --format '{{.ImageName}}' </dev/null) || DEVBOX_IMAGE=
      export DEVBOX_ADD_DIRS
      [ -z "$DEVBOX_IMAGE" ] && unset DEVBOX_IMAGE || export DEVBOX_IMAGE
    fi
    # Unpinned on purpose: an update must reach past the pinned commit the user
    # installed from. Only publish-up-sh.yml writes devbox-bootstrap main, from
    # reviewed dotfiles main, and Renovate moves the README pin to that same
    # commit. The script runs only after a complete download over HTTPS.
    echo "devbox: Downloading the published updater" >&2
    t=$(mktemp)
    trap 'rm -f "$t"' EXIT
    curl -fsSL https://raw.githubusercontent.com/jessieroman/devbox-bootstrap/main/up.sh -o "$t"
    sh "$t" ;;
  setup)
    shift
    up
    case ${1-} in collie) ;; *) seed_send ;; esac
    exec podman exec -it devbox devbox-setup "$@" ;;
  status)
    podman container exists devbox </dev/null ||
      { echo "devbox: no devbox container yet. Run: devbox update"; exit 1; }
    podman inspect devbox --format 'state:   {{.State.Status}}
image:   {{.ImageName}}
folders: {{index .Config.Labels "devbox.folders"}}' </dev/null ;;
  doctor)
    # Read-only: never start or create the devbox, unlike `up`.
    podman container exists devbox </dev/null ||
      { echo "devbox: no devbox container, cannot compare" >&2; exit 2; }
    [ "$(podman inspect devbox --format '{{.State.Running}}' </dev/null)" = true ] ||
      { echo "devbox: stopped, run 'devbox admin' first, cannot compare" >&2; exit 2; }
    rc=0
    command -v chezmoi >/dev/null 2>&1 ||
      { echo "host: chezmoi not installed, cannot compare" >&2; exit 2; }
    echo "host source: $(chezmoi git -- rev-parse HEAD </dev/null 2>/dev/null || echo unknown)"
    r=$(podman inspect devbox --format '{{index .Config.Labels "devbox.source-rev"}}' </dev/null) || r=
    case $r in '' | '<no value>' | unknown) r=unknown ;; esac
    echo "devbox source: $r"
    # -x dirs: a directory mode difference (MM .omp/agent) is benign and would fail every run.
    # chezmoi derives file modes from the umask, so a shell with another umask than the
    # one that applied the files lists them all. Real drift shows under every umask.
    d=$(umask 077; chezmoi status -x dirs </dev/null) || { echo "host: chezmoi status failed" >&2; exit 2; }
    for m in 022 002; do
      [ -n "$d" ] || break
      s=$(umask "$m"; chezmoi status -x dirs </dev/null) || { echo "host: chezmoi status failed" >&2; exit 2; }
      d=$(printf '%s\n' "$d" | grep -Fx -e "$s") || d=
    done
    [ -z "$d" ] || { echo "host drift:"; echo "$d"; rc=1; }
    # devbox-start never runs the scripts: the image holds their tools. They always look pending.
    d=$(podman exec devbox chezmoi status -x dirs,scripts </dev/null) || { echo "devbox: chezmoi status failed" >&2; exit 2; }
    [ -z "$d" ] || { echo "devbox drift:"; echo "$d"; rc=1; }
    [ "$rc" -ne 0 ] || echo "no drift"
    exit "$rc" ;;
  shell)
    agent_up
    podman exec devbox-agent mkdir -p /home/ubuntu/git </dev/null
    exec podman exec -it -w /home/ubuntu/git devbox-agent zsh ;;
  edad)
    # A one-shot container from the image: no devbox-home volume, no network, so an
    # agent in the devbox cannot edit this code or write this state.
    shift
    command=${1:-}
    task=${4:-}
    set -- --entrypoint /home/ubuntu/.local/bin/edad "$DEVBOX_IMG" -m edad "$@"
    if [ -n "${EDAD_COORDINATOR_STATE-}" ]; then
      case "$command" in
        status | add-approval) ;;
        *) echo "edad: command not allowed in the coordinator intake" >&2; exit 2 ;;
      esac
      case "$EDAD_COORDINATOR_STATE" in
        *:* | /) echo "edad: invalid coordinator state path" >&2; exit 2 ;;
        /*) ;;
        *) echo "edad: coordinator state must be an absolute directory" >&2; exit 2 ;;
      esac
      state=$(cd -P "$EDAD_COORDINATOR_STATE" && pwd -P) || exit 2
      [ "$state" = "$EDAD_COORDINATOR_STATE" ] ||
        { echo "edad: coordinator state path must be canonical" >&2; exit 2; }
      set -- --read-only --cap-drop all --env EDAD_COORDINATOR_STATE=/var/lib/edad "$@"
    else
      state=$HOME/.config/devbox/edad
      mkdir -p "$state"
      # Preserve legacy behavior outside the opt-in coordinator intake.
      f=$(podman inspect devbox --format '{{index .Config.Labels "devbox.folders"}}' </dev/null) || f=
      [ "$f" != "<no value>" ] || f=
      old=$IFS; IFS=,
      for d in $f; do set -- -v "$d:$d" "$@"; done
      IFS=$old
    fi
    if [ -f "$HOME/.config/devbox/record-signers" ]; then
      set -- -v "$HOME/.config/devbox/record-signers:/etc/edad/record_signers:ro" \
        --env EDAD_RECORD_SIGNERS=/etc/edad/record_signers "$@"
    fi
    set -- podman run --rm --pull=never --network none --workdir /var/lib/edad \
      --userns keep-id:uid=1000,gid=1000 --user 1000:1000 --security-opt label=disable \
      -v "$state:/var/lib/edad" "$@"
    case "$command" in
      add-approval|add-evidence|regress-add)
        shift 2
        exec podman run --interactive "$@" ;;
      deliver)
        rc=0
        result=$("$@" </dev/null) || rc=$?
        if [ -n "$result" ]; then printf '%s\n' "$result"; fi
        if [ "$rc" = 1 ] && [ "$result" = AWAITING_APPROVAL ]; then
          # The host deadline covers a stalled podman exec. Without timeout(1), skip the notice.
          if command -v timeout >/dev/null; then
            timeout -k 1 8 podman exec devbox-agent timeout 5 herdr notification show \
              "EDAD AWAITING_APPROVAL $task" \
              --body 'Pipe the approval line into devbox edad add-approval DB. Use the delivery DB.' \
              </dev/null >/dev/null 2>&1 || :
          fi
        fi
        exit "$rc" ;;
      *) exec "$@" </dev/null ;;
    esac ;;
  *) usage >&2; exit 2 ;;
esac
DEVBOX
chmod 755 "$new"
mv -f "$new" "$bin/devbox"
case ":$PATH:" in
  *":$bin:"*) ;;
  *) say "$bin is not on your PATH. Add this line to ~/.bashrc or ~/.zshrc:"
     # shellcheck disable=SC2016 # print the line literally
     say '  export PATH="$HOME/.local/bin:$PATH"' ;;
esac

# 9. One-time setup: logins, git identity, model endpoints, host bridges.
# Answers live in the devbox-home volume, so later runs skip this step.
say "Checking first-run setup"
if ! podman exec devbox test -f /home/ubuntu/.config/devbox/setup-done </dev/null 2>/dev/null; then
  if have_tty; then
    "$bin/devbox" setup </dev/tty
  else
    say "finish setup in a terminal: podman exec -it devbox devbox-setup"
  fi
fi
# 10. Open the isolated agent devbox in this terminal, never herdr in `devbox`.
if have_tty; then
  say "Opening Herdr in the agent devbox"
  exec "$bin/devbox" </dev/tty
fi
say "ready. Run: devbox"
