# agent-sandboxed: run an AI coding agent (or any command) in a bubblewrap sandbox.
#
#   agent-sandboxed <agent> [options] [dir...] [-- command [args...]]
#   agent-sandboxed claude ...     # also: claude-sandboxed ...
#   agent-sandboxed opencode ...   # also: opencode-sandboxed ...
#
# <agent> is claude or opencode. Directories are bound read-write (default:
# the current directory; relative paths are resolved against $PWD). The
# command defaults to the agent, which also gets its sandbox-only settings.
#
# Options:
#   --ro DIR          also bind DIR read-only (repeatable)
#   --chdir DIR       start in DIR (default: the first directory)
#   --podman=DIR      share a dedicated user's podman socket from DIR (see
#                     setup-agent-podman). no podman socket is shared unless
#                     this is given
#   --no-kube         don't bind ~/.kube/config (bound read-only by default
#                     when it exists; only safe when the cluster runs as that
#                     dedicated user)
#   --init SCRIPT     shell snippet to run inside before the command
#   --env NAME[=VAL]  pass an environment variable in: NAME forwards its
#                     current value (if set). the sandbox otherwise starts
#                     with a clean environment & only basics (HOME, PATH,
#                     LANG, TERM, EDITOR, …) are kept (repeatable)
#   --port N          also reach host localhost:N (TCP; repeatable). the
#                     sandbox has its own network namespace (via pasta):
#                     internet & DNS work, but not the host's abstract unix
#                     sockets (i.e. X11) or services on its localhost, except
#                     the kubeconfig's API server port & these
#   --host-net        share the host's network namespace instead
#
# Environment (per agent):
#   CLAUDE_SANDBOXED_SETTINGS / OPENCODE_SANDBOXED_SETTINGS
#                               sandbox-only settings (claude: --settings,
#                               opencode: OPENCODE_CONFIG)
#                               (default: ~/.dotfiles/<agent>/sandbox-settings.json)
#   CLAUDE_SANDBOXED_GH_CONFIG / OPENCODE_SANDBOXED_GH_CONFIG
#                               the sandbox's own gh login
#                               (default: ~/.config/gh-<agent>)
#
# Sandboxed sessions get <AGENT>_BWRAP_SANDBOX=1 so hooks can tell them apart.
#
# Project wrappers can call this directly (from ~/.zshrc.local), i.e.:
#
#   myproject() { agent-sandboxed claude ~/src/myproject -- "$@"; }
#
# A command starting with an option is passed to the agent, so
# `myproject --resume` runs `claude --resume`.

agent-sandboxed() {
  local agent="${1:?agent-sandboxed needs an agent: claude or opencode}"
  shift
  local label="$agent-sandboxed"
  local runtime_dir="/run/user/$(id -u)"
  local settings gh_config managed_dir agent_bin marker
  local podman_dir="" kube="$HOME/.kube/config"
  local chdir="" init="" signkey="" isolate_net=1 dir tmp rc prune=0 live target
  local -i i
  local -a config_rw=() config_ro=() config_files=() config_links_live=() \
    config_links_target=() rw_dirs=() ro_dirs=() args=() host_ports=() runner=() env_vars=()

  case "$agent" in
    claude)
      settings="${CLAUDE_SANDBOXED_SETTINGS:-$HOME/.dotfiles/claude/sandbox-settings.json}"
      gh_config="${CLAUDE_SANDBOXED_GH_CONFIG:-$HOME/.config/gh-claude}"
      managed_dir=/etc/claude-code
      agent_bin="$HOME/.local/bin/claude"
      config_rw=("$HOME/.claude")
      config_files=("$HOME/.claude.json")
      config_links_live=("$HOME/.claude/settings.json")
      config_links_target=("$HOME/.dotfiles/claude/settings.json")
      marker=CLAUDE_BWRAP_SANDBOX
      prune=1
      ;;
    opencode)
      settings="${OPENCODE_SANDBOXED_SETTINGS:-$HOME/.dotfiles/opencode/sandbox-settings.json}"
      gh_config="${OPENCODE_SANDBOXED_GH_CONFIG:-$HOME/.config/gh-opencode}"
      managed_dir=/etc/opencode
      agent_bin="$HOME/.opencode/bin/opencode"
      config_ro=("$HOME/.config/opencode")
      config_rw=(
        "$HOME/.cache/opencode"
        "$HOME/.local/share/opencode" "$HOME/.local/state/opencode"
      )
      config_links_live=(
        "$HOME/.config/opencode/opencode.json"
        "$HOME/.config/opencode/opencode.jsonc"
      )
      config_links_target=(
        "$HOME/.dotfiles/opencode/opencode.json"
        "$HOME/.dotfiles/opencode/opencode.jsonc"
      )
      # local Ollama, which opencode.json points at
      host_ports+=(11434)
      marker=OPENCODE_BWRAP_SANDBOX
      ;;
    *)
      echo "agent-sandboxed: unknown agent: $agent (expected claude or opencode)" >&2
      return 2
      ;;
  esac

  # --- options ------------------------------------------------------------

  while (( $# )); do
    case "$1" in
      --ro) ro_dirs+=("${2:?--ro needs a directory}"); shift 2 ;;
      --ro=*) ro_dirs+=("${1#*=}"); shift ;;
      --chdir) chdir="${2:?--chdir needs a directory}"; shift 2 ;;
      --chdir=*) chdir="${1#*=}"; shift ;;
      --podman=*) podman_dir="${1#*=}"; shift ;;
      --no-kube) kube=""; shift ;;
      --init) init="${2?--init needs a script}"; shift 2 ;;
      --init=*) init="${1#*=}"; shift ;;
      --isolate-net) isolate_net=1; shift ;;  # the default; kept for scripts
      --host-net) isolate_net=""; shift ;;
      --port) host_ports+=("${2:?--port needs a port}"); shift 2 ;;
      --port=*) host_ports+=("${1#*=}"); shift ;;
      --env) env_vars+=("${2:?--env needs a variable}"); shift 2 ;;
      --env=*) env_vars+=("${1#*=}"); shift ;;
      --) shift; break ;;
      -*) echo "$label: unknown option: $1" >&2; return 2 ;;
      *) rw_dirs+=("$1"); shift ;;
    esac
  done
  (( ${#rw_dirs} )) || rw_dirs=("$PWD")
  # bwrap needs absolute paths for binds & --chdir, so resolve relative args
  rw_dirs=("${rw_dirs[@]:a}")
  ro_dirs=("${ro_dirs[@]:a}")
  chdir="${chdir:-${rw_dirs[1]}}"
  chdir="${chdir:a}"
  settings="${settings:a}"
  gh_config="${gh_config:a}"
  [[ -n "$podman_dir" ]] && podman_dir="${podman_dir:a}"
  if (( ! $# )) || [[ "$1" == -* ]]; then
    set -- "$agent" "$@"
  fi

  # --- host prerequisites ---------------------------------------------------

  for dir in "${rw_dirs[@]}" "${ro_dirs[@]}"; do
    if [[ ! -d "$dir" ]]; then
      echo "$label: not a directory: $dir" >&2
      return 1
    fi
  done

  # the agent's config is writable (or linked into your dotfiles), so a
  # session could replace it & change what unsandboxed sessions load; refuse
  # when a managed config no longer links to your dotfiles
  for (( i = 1; i <= ${#config_links_live}; i++ )); do
    live="${config_links_live[i]}"
    target="${config_links_target[i]}"
    if [[ -e "$target" && "$(readlink -f "$live")" != "$(readlink -f "$target")" ]]; then
      echo "$label: $live no longer links to $target; check it first" >&2
      return 1
    fi
  done

  # the sandbox gets its own gh login, stored as a plain token in hosts.yml
  # since it can't reach your keyring
  if [[ ! -s "$gh_config/hosts.yml" ]]; then
    cat >&2 <<EOF
$label: no gh login for the sandbox at $gh_config

create one (this doesn't touch your own gh login):

  GH_CONFIG_DIR="$gh_config" gh auth login --insecure-storage

--insecure-storage keeps the token in $gh_config/hosts.yml instead of
your keyring, which the sandbox can't reach. to limit what the sandbox can
do, use a fine-grained token scoped to the repositories it needs instead:

  GH_CONFIG_DIR="$gh_config" gh auth login --insecure-storage --with-token < token.txt
EOF
    return 1
  fi

  # the key git signs commits with: user.signingkey, or else the key for
  # user.email (git's fallback). empty when commits aren't signed.
  if [[ "$(git config --global --bool --get commit.gpgsign)" == true ]]; then
    signkey="$(git config --global --get user.signingkey ||
      git config --global --get user.email)"
  fi
  if [[ -n "$signkey" ]]; then
    # start the host gpg agent & keyboxd so the sandbox never autostarts its own
    gpg-connect-agent /bye >/dev/null 2>&1
    gpg-connect-agent --keyboxd /bye >/dev/null 2>&1
    # cache the passphrase now (prompts once on the host if not already cached)
    if ! echo | gpg --batch --pinentry-mode ask -u "$signkey" --clearsign >/dev/null; then
      echo "$label: gpg unlock failed for $signkey" >&2
      return 1
    fi
  fi

  # bwrap refuses to start when a bind source is missing; say why instead
  if [[ -n "$podman_dir" && ! -S "$podman_dir/podman.sock" ]]; then
    echo "$label: no podman socket at $podman_dir; run setup-agent-podman" >&2
    return 1
  fi

  if [[ -n "$isolate_net" ]] && ! command -v pasta >/dev/null; then
    echo "$label: needs pasta (dnf install passt), or use --host-net" >&2
    return 1
  fi

  # generated files bound into the sandbox (removed when it exits). files
  # rather than --ro-bind-data fds, which pasta may not pass through.
  tmp="$(mktemp -d)" || return 1
  print no-autostart > "$tmp/gpg.conf"

  # a clean environment (i.e. no tokens or desktop sockets); what's needed is
  # set below. must come before any --setenv.
  args+=(--clearenv)

  # --- network ---------------------------------------------------------------

  if [[ -n "$isolate_net" ]]; then
    # the cluster's API server, when it's on the host's localhost
    if [[ -n "$kube" && -e "$kube" ]] &&
      [[ "$(kubectl --kubeconfig "$kube" config view --minify \
        -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)" =~ \
        '^https?://(127\.0\.0\.1|localhost):([0-9]+)' ]]; then
      host_ports+=("$match[2]")
    fi
    host_ports=(${(u)host_ports})
    # pasta's DNS forwarder; the host's resolver (i.e. systemd-resolved on
    # 127.0.0.53) doesn't exist inside the new namespace
    print "nameserver 169.254.1.1" > "$tmp/resolv.conf"
    args+=(--ro-bind "$tmp/resolv.conf" /etc/resolv.conf)
    runner=(
      pasta --config-net --quiet
      --dns-forward 169.254.1.1
      # no route to the host's localhost, except these TCP ports
      --no-map-gw
      -T "${(j:,:)host_ports:-none}"
      # nothing forwarded into the sandbox
      -t none -u none -U none
      --
    )
  else
    args+=(--ro-bind /etc/resolv.conf /etc/resolv.conf)
  fi

  # --- namespaces & pseudo filesystems ---------------------------------------

  args+=(
    # run as you: pasta's user namespace makes you root (uid 0), which breaks
    # tools that key off the uid (i.e. gpg looks for /run/user/0/gnupg)
    --unshare-user --uid "$(id -u)" --gid "$(id -g)"
    --unshare-pid
    --die-with-parent
    # pasta's namespace, or with --host-net the host's, which also shares its
    # abstract unix sockets (i.e. X11) & localhost services
    --share-net
    --proc /proc
    --dev /dev
    --dev-bind /dev/tty /dev/tty
    --tmpfs /tmp
  )

  # --- system (read-only) -----------------------------------------------------

  args+=(
    --ro-bind /usr /usr
    --ro-bind /lib /lib
    --ro-bind /lib64 /lib64
    --ro-bind /bin /bin
    --ro-bind /etc/hosts /etc/hosts
    --ro-bind /etc/passwd /etc/passwd
    --ro-bind /etc/group /etc/group
    --ro-bind /etc/ssl /etc/ssl
    --ro-bind /etc/pki /etc/pki
    # openssl config; node won't start without it
    --ro-bind /etc/crypto-policies /etc/crypto-policies
  )
  # agent managed settings (i.e. deny rules), so they apply here too
  if [[ -d "$managed_dir" ]]; then
    args+=(--ro-bind "$managed_dir" "$managed_dir")
  fi

  # --- agent & tool config ----------------------------------------------------

  args+=(--ro-bind "$agent_bin" "$agent_bin")
  for dir in "${config_rw[@]}"; do
    mkdir -p "$dir" || return 1
    args+=(--bind "$dir" "$dir")
  done
  # read-only so a session can't drop a plugin that later runs in your
  # unsandboxed opencode
  for dir in "${config_ro[@]}"; do
    [[ -d "$dir" ]] && args+=(--ro-bind "$dir" "$dir")
  done
  for dir in "${config_files[@]}"; do
    [[ -e "$dir" ]] && args+=(--bind "$dir" "$dir")
  done
  # a sandbox-only gh login, not your own
  args+=(--bind "$gh_config" "$HOME/.config/gh")
  for dir in ".dotfiles/$agent" .gitconfig .gitignore_global; do
    [[ -e "$HOME/$dir" ]] && args+=(--ro-bind "$HOME/$dir" "$HOME/$dir")
  done

  # --- gpg: commit signing through the host agent -----------------------------

  if [[ -n "$signkey" ]]; then
    local gpg_sockets="$(gpgconf --list-dirs socketdir)"
    args+=(
      # an empty gnupg home: no secret keys or revocation certificates
      --tmpfs "$HOME/.gnupg"
      # fail instead of starting an agent/keyboxd inside the sandbox
      --ro-bind "$tmp/gpg.conf" "$HOME/.gnupg/gpg.conf"
      # the restricted agent socket (signing yes; key export etc. no) & keyboxd
      # started above; not the ssh or browser sockets
      --bind "$gpg_sockets/S.gpg-agent.extra" "$gpg_sockets/S.gpg-agent"
      --bind "$gpg_sockets/S.keyboxd" "$gpg_sockets/S.keyboxd"
    )
    for dir in common.conf trustdb.gpg; do
      [[ -e "$HOME/.gnupg/$dir" ]] && args+=(--ro-bind "$HOME/.gnupg/$dir" "$HOME/.gnupg/$dir")
    done
  fi

  # --- display: clipboard via wayland -----------------------------------------

  # only the wayland socket; when unset this would bind all of $runtime_dir
  if [[ -n "$WAYLAND_DISPLAY" ]]; then
    args+=(--bind "$runtime_dir/$WAYLAND_DISPLAY" "$runtime_dir/$WAYLAND_DISPLAY")
  fi

  # --- containers & kubernetes ---------------------------------------------------

  if [[ -n "$podman_dir" ]]; then
    args+=(
      --bind "$podman_dir" "$podman_dir"
      --setenv CONTAINER_HOST "unix://$podman_dir/podman.sock"
      --setenv DOCKER_HOST "unix://$podman_dir/podman.sock"
    )
  fi
  if [[ -n "$kube" && -e "$kube" ]]; then
    args+=(--ro-bind "$kube" "$kube")
  fi

  # --- projects -----------------------------------------------------------------

  for dir in "${rw_dirs[@]}"; do
    args+=(--bind "$dir" "$dir")
  done
  for dir in "${ro_dirs[@]}"; do
    args+=(--ro-bind "$dir" "$dir")
  done
  args+=(--chdir "$chdir")

  # --- environment --------------------------------------------------------------

  # basics from your environment (locale, terminal, editor, …); nothing that
  # points at credentials or things the sandbox can't reach (i.e. DISPLAY,
  # DBUS_SESSION_BUS_ADDRESS, SSH_AUTH_SOCK)
  local -a keep=(
    HOME USER LOGNAME SHELL PATH LANG TZ ${(k)parameters[(I)LC_*]}
    TERM COLORTERM EDITOR VISUAL GIT_EDITOR PAGER LESS GPG_TTY
    KIND_EXPERIMENTAL_PROVIDER XDG_SESSION_TYPE
  )
  [[ -n "$WAYLAND_DISPLAY" ]] && keep+=(WAYLAND_DISPLAY)
  local var
  for var in "${keep[@]}" "${env_vars[@]}"; do
    if [[ "$var" == *=* ]]; then
      args+=(--setenv "${var%%=*}" "${var#*=}")
    elif [[ -n "${(P)var}" ]]; then
      args+=(--setenv "$var" "${(P)var}")
    fi
  done

  args+=(
    --setenv XDG_RUNTIME_DIR "$runtime_dir"
    # marks sandboxed sessions, i.e. for an outside-the-sandbox hook
    --setenv "$marker" 1
  )

  # git talks to github over https with the sandbox's gh token (fetch only,
  # if that token is read-only), even for ssh remotes. sandbox-only config
  # via env, so the host's ~/.gitconfig is untouched.
  local -a git_config=(
    credential.https://github.com.helper ''   # drop any inherited helpers
    credential.https://github.com.helper '!gh auth git-credential'
    url.https://github.com/.insteadOf git@github.com:
    url.https://github.com/.insteadOf ssh://git@github.com/
  )
  args+=(--setenv GIT_CONFIG_COUNT $(( ${#git_config} / 2 )))
  for (( i = 1; i <= ${#git_config}; i += 2 )); do
    args+=(
      --setenv GIT_CONFIG_KEY_$(( (i - 1) / 2 )) "${git_config[i]}"
      --setenv GIT_CONFIG_VALUE_$(( (i - 1) / 2 )) "${git_config[i+1]}"
    )
  done

  # --- run ------------------------------------------------------------------------

  # the agent gets its sandbox-only permissions (i.e. gh with the limited token)
  if [[ "$1" == "$agent" && -f "$settings" ]]; then
    args+=(--ro-bind "$settings" "$settings")
    case "$agent" in
      claude) set -- "$agent" --settings "$settings" "${@:2}" ;;
      opencode) args+=(--setenv OPENCODE_CONFIG "$settings") ;;
    esac
  fi

  # an absolute path: pasta runs confined (pasta_t) & would otherwise search
  # $PATH, which SELinux denies for directories like ~/.local/bin
  "${runner[@]}" "${commands[bwrap]:-bwrap}" "${args[@]}" \
    /bin/sh -c "${init}"$'\nexec "$@"' sh "$@"
  rc=$?
  rm -rf "$tmp"
  (( prune )) && _claude_sandboxed_prune_spares "$settings"
  return $rc
}

# claude's background-session supervisor starts inside each sandbox (it can't
# reach one outside) & pre-starts a spare session. the sandbox's exit kills
# it, leaving a failed, never-prompted "bg" entry in the sessions list every
# launch. remove those (only ones launched with the sandbox settings) with
# `claude rm`. note: ~/.claude/jobs isn't a stable interface, so if it
# changes this just stops matching.
_claude_sandboxed_prune_spares() {
  local settings="$1" state
  command -v jq >/dev/null || return 0
  for state in "$HOME"/.claude/jobs/*/state.json(N); do
    jq -e --arg settings "$settings" '
      .state == "failed" and .template == "bg"
        and (.detail // "" | startswith("(idle"))
        and ((.respawnFlags // []) | index($settings) != null)
    ' "$state" >/dev/null 2>&1 || continue
    claude rm "${${state:h}:t}" >/dev/null 2>&1
  done
  return 0
}

claude-sandboxed() { agent-sandboxed claude "$@"; }
opencode-sandboxed() { agent-sandboxed opencode "$@"; }
