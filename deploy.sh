#!/bin/sh
#
# Runs on your laptop. Copies the tree to a router and installs it.
#
#   ./deploy.sh myrouter        # any Host from ~/.ssh/config
#   ./deploy.sh root@192.0.2.1  # or an address
#
set -e

HOST="${1:-}"
[ -z "$HOST" ] && { echo "usage: $0 <ssh-host>" >&2; exit 1; }

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
REMOTE_DIR=/tmp/gl-ts-killswitch

echo "deploying to $HOST"

ssh "$HOST" "rm -rf $REMOTE_DIR && mkdir -p $REMOTE_DIR"
tar -C "$SRC_DIR" -cf - src etc install.sh | ssh "$HOST" "tar -C $REMOTE_DIR -xf -"
ssh "$HOST" "chmod +x $REMOTE_DIR/install.sh && sh $REMOTE_DIR/install.sh"

echo
echo "deployed. now, on the router:"
echo "  ssh $HOST 'gl-ts-killswitch status'"
