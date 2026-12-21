# agent-sandboxed: run an AI coding agent (or any command) in a bubblewrap sandbox.
#
#   agent-sandboxed <agent> [options] [dir...] [-- command [args...]]
#   agent-sandboxed <agent> --join[=PID] [-- command [args...]]
#   agent-sandboxed <agent> --join --list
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
# Joining (instead of the options above):
#   --join            run the command in the agent's running sandbox (the only
#                     one; with several, pick one by pid) instead of a new one.
#                     it gets that sandbox's environment, binds & network, not
#                     yours. the command defaults to the agent (for claude,
#                     its agent view: attach to a running session there or
#                     start one; pass any argument, i.e. -n NAME, to start a
#                     session directly)
#   --join=PID        join the sandbox with that pid (see --join --list)
#   --join --list     list the agent's running sandboxes
#
# One claude sandbox at a time: claude's background sessions are run by a
# daemon inside the sandbox that started it, which a second sandbox can't
# reach, so its own daemon takes the sessions over in the shared ~/.claude
# (marking them dead, rewriting the roster & starting 2nd copies). so while a
# claude sandbox runs, claude-sandboxed joins it when given the same options
# (i.e. the same project wrapper, from another terminal or over ssh), opening
# agent view when no arguments are given, & refuses otherwise. --env values aren't compared, only names.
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

  case "$1" in
    --join) shift; _agent_sandboxed_join "$marker" "$agent" "" "$@"; return ;;
    --join=*)
      local join_pid="${1#*=}"
      shift
      _agent_sandboxed_join "$marker" "$agent" "$join_pid" "$@"
      return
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

  # --- one claude sandbox at a time -----------------------------------------

  # the options that make a sandbox (by name only for --env, so no values or
  # tokens end up in it), to tell whether a running one can be joined
  local lock="" fp="" lock_fd=""
  if [[ "$agent" == claude ]]; then
    lock="$runtime_dir/$agent-sandboxed.lock"
    fp="$(print -rn -- "${(j:|:)${(@qq)rw_dirs}}" "${(j:|:)${(@qq)ro_dirs}}" \
      "$chdir" "$init" "$podman_dir" "$kube" "$isolate_net" \
      "${(j:,:)host_ports}" "${(j:,:)${env_vars[@]%%=*}}" | sha256sum)"
    fp="${fp[1,16]}"
    # one's running: join it or refuse now, before any setup. the lock is only
    # taken below, right before starting, so no early return can leave it held
    if [[ -n "$(_agent_sandboxed_sandboxes "$marker")" ]]; then
      _agent_sandboxed_autojoin "$marker" "$agent" "$lock" "$fp" "$@"
      [[ "${reply[1]}" == done ]] && return "${reply[2]}"
      # it exited meanwhile; start one below
      lock_fd="${reply[2]}"
      exec {lock_fd}>&-
      lock_fd=""
    fi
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

  # held (by this shell, which waits for the sandbox) for the sandbox's
  # lifetime. a launch that raced this one & started first is joined (or
  # refused) instead.
  if [[ -n "$lock" ]]; then
    _agent_sandboxed_autojoin "$marker" "$agent" "$lock" "$fp" "$@"
    if [[ "${reply[1]}" == done ]]; then
      rm -rf "$tmp"
      return "${reply[2]}"
    fi
    lock_fd="${reply[2]}"
    args+=(--setenv "${marker}_CONFIG" "$fp")
  fi

  # the agent gets its sandbox-only permissions (i.e. gh with the limited
  # token). opencode's come through the environment, so any opencode run in
  # the sandbox (i.e. from `-- sh` or a join) gets them too
  if [[ -f "$settings" ]]; then
    args+=(--ro-bind "$settings" "$settings")
    case "$agent" in
      claude) [[ "$1" == claude ]] && set -- claude --settings "$settings" "${@:2}" ;;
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
  [[ -n "$lock_fd" ]] && exec {lock_fd}>&-
  return $rc
}

# --- joining a running sandbox ---------------------------------------------------

# one line per running sandbox of an agent: <pid> <started> <cwd>. a sandbox is
# a pid namespace (other than our own) with processes marked <marker>=1; <pid>
# is its oldest marked process, the command agent-sandboxed started. bwrap's
# own init is skipped: it has the environment bwrap was started with.
_agent_sandboxed_sandboxes() {
  emulate -L zsh
  local marker="$1" self_ns="$(readlink /proc/self/ns/pid)" p ns
  local -A oldest
  for p in /proc/<->(Nn:t); do
    ns="$(readlink /proc/$p/ns/pid 2>/dev/null)" || continue
    [[ "$ns" == "$self_ns" || -n "${oldest[$ns]}" ]] && continue
    { [[ "$(</proc/$p/comm)" == bwrap ]] } 2>/dev/null && continue
    grep -qxz "$marker=1" /proc/$p/environ 2>/dev/null || continue
    oldest[$ns]=$p # in ascending pid order (the n qualifier)
  done
  for p in ${(on)${(v)oldest}}; do
    print -r -- "$p $(ps -o lstart= -p $p | tr -s ' ') $(readlink /proc/$p/cwd)"
  done
}

# runs a command inside a running sandbox: nsenter into its namespaces, with its
# environment (but this terminal's TERM) & working directory, & no-new-privs
# like the rest of the sandbox. it ends with the sandbox (its pid namespace).
# args: <marker> <agent> <pid or ""> [--list | [--] command...]
_agent_sandboxed_join() {
  emulate -L zsh
  local marker="$1" agent="$2" pid="$3" label="$2-sandboxed"
  local settings="" ns flag net user p
  local -a sandboxes cmd env_vars target_args own=() hop=()
  shift 3

  if [[ "$1" == --list ]]; then
    _agent_sandboxed_sandboxes "$marker"
    return
  fi
  [[ "$1" == -- ]] && shift
  cmd=("$@")
  (( $#cmd )) || cmd=("$agent")
  # a bare claude opens agent view, to attach to (or dispatch) a session in the
  # sandbox rather than starting one; any argument starts a session as usual
  [[ "$agent" == claude && "${cmd[*]}" == claude ]] && cmd=(claude agents)

  if [[ -z "$pid" ]]; then
    sandboxes=("${(@f)$(_agent_sandboxed_sandboxes "$marker")}")
    sandboxes=(${sandboxes:#})
    if (( $#sandboxes == 0 )); then
      print -u2 "$label: no running sandbox to join"
      return 1
    elif (( $#sandboxes > 1 )); then
      print -u2 "$label: several sandboxes are running; pick one with --join=PID:"
      print -u2 -l -- "${sandboxes[@]}"
      return 1
    fi
    pid="${sandboxes[1]%% *}"
  fi
  if ! grep -qxz "$marker=1" /proc/$pid/environ 2>/dev/null; then
    print -u2 "$label: $pid isn't a sandboxed $agent process"
    return 1
  fi

  env_vars=("${(@0)$(</proc/$pid/environ)}")
  env_vars=(${env_vars:#(TERM|COLORTERM)=*} ${TERM:+TERM=$TERM} ${COLORTERM:+COLORTERM=$COLORTERM})

  # claude gets the --settings the sandbox's claude was started with (opencode's
  # OPENCODE_CONFIG comes with the environment)
  if [[ "$agent" == claude && "${cmd[1]}" == claude ]]; then
    target_args=("${(@0)$(</proc/$pid/cmdline)}")
    p=${target_args[(i)--settings]}
    (( p < $#target_args )) && settings="${target_args[p+1]}"
    [[ -n "$settings" ]] && cmd=(claude --settings "$settings" "${cmd[@]:1}")
  fi

  # the namespaces the sandbox has of its own (it shares uts & ipc with the
  # host, & the network with --host-net). joining one it shares fails: inside
  # its user namespace there's no capability over the outer ones.
  for ns flag in mnt --mount pid --pid uts --uts ipc --ipc; do
    [[ "$(readlink /proc/$pid/ns/$ns)" != "$(readlink /proc/self/ns/$ns)" ]] && own+=($flag)
  done

  # the network namespace is pasta's, owned by pasta's user namespace (the
  # parent of the sandbox's), so join those two first, from the closest
  # ancestor in them (the outer bwrap)
  net="$(readlink /proc/$pid/ns/net)"
  user="$(readlink /proc/$pid/ns/user)"
  p=$pid
  if [[ "$net" != "$(readlink /proc/self/ns/net)" ]]; then
    while p="$(awk '/^PPid:/ { print $2 }' /proc/$p/status 2>/dev/null)" && (( p > 1 )); do
      if [[ "$(readlink /proc/$p/ns/net)" == "$net" && "$(readlink /proc/$p/ns/user)" != "$user" ]]; then
        hop=(nsenter --target "$p" --user --net --preserve-credentials --)
        break
      fi
    done
    if (( ! $#hop )); then
      print -u2 "$label: can't find the owner of $pid's network namespace"
      return 1
    fi
  fi

  # --root & --wd: the sandbox's root & working directory, taken from the
  # process (a --wd=PATH would be opened outside the sandbox's root, so getcwd
  # fails & claude says its directory no longer exists). nsenter has full
  # capabilities in the sandbox's user namespace, but they're dropped at exec
  # since we're not uid 0 there; setpriv adds no-new-privs, which bwrap sets.
  "${hop[@]}" nsenter --target "$pid" --user "${own[@]}" \
    --preserve-credentials --root --wd -- \
    setpriv --no-new-privs -- \
    env -i "${env_vars[@]}" "${cmd[@]}"
}

# with a sandbox of the agent running, joins it when it was started with the
# same options (fingerprint) or refuses; otherwise takes the lock that marks
# one as running. sets reply=(start FD), keeping FD open (close it once the
# sandbox exits), or reply=(done RC) after joining or refusing.
# args: <marker> <agent> <lock> <fingerprint> command...
_agent_sandboxed_autojoin() {
  emulate -L zsh
  zmodload -F zsh/system b:zsystem
  local marker="$1" agent="$2" lock="$3" fp="$4" label="$2-sandboxed"
  local fd line pid running
  local -i i
  local -a sandboxes environ
  shift 4
  reply=()

  : >> "$lock" # zsystem flock doesn't create it
  if zsystem flock -t 0 -f fd "$lock" 2>/dev/null; then
    reply=(start "$fd")
    return
  fi

  # one is running (or still starting): wait for it to show up
  for (( i = 0; i < 50; i++ )); do
    sandboxes=("${(@f)$(_agent_sandboxed_sandboxes "$marker")}")
    sandboxes=(${sandboxes:#})
    (( $#sandboxes )) && break
    sleep 0.1
  done
  for line in "${sandboxes[@]}"; do
    pid="${line%% *}"
    environ=("${(@0)$(</proc/$pid/environ)}")
    running="${${(@M)environ:#${marker}_CONFIG=*}#*=}"
    if [[ "$running" == "$fp" ]]; then
      print -u2 "$label: joining the running sandbox ($line)"
      _agent_sandboxed_join "$marker" "$agent" "$pid" -- "$@"
      reply=(done $?)
      return
    fi
  done

  if (( $#sandboxes )); then
    print -u2 "$label: a sandbox started with other options is running:"
    print -u2 -l -- "  ${^sandboxes[@]}"
  else
    print -u2 "$label: $lock is locked, but no sandbox is running"
  fi
  print -u2 "$agent's background sessions break with two sandboxes, so this won't start another. exit that one first, or use the same options to join it."
  reply=(done 1)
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
