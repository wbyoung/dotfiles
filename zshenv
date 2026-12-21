# read by every zsh, including the non-interactive ones that ssh runs commands
# with, so keep it to environment that those need.

# mosh-server (started over ssh) ends a session once the client has been gone
# this long (in seconds). a mosh session otherwise outlives the client dropping
# off the network indefinitely, holding anything it runs, i.e. the sleep
# inhibitor of bin/tmux-keep-awake.
export MOSH_SERVER_NETWORK_TMOUT=3600
