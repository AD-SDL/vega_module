#!/usr/bin/env bash
#
# launch_rollout.sh -- run an autonomous policy ROLLOUT on the Vega-1 Pro, ON its Thor Jetson.
#
#   ./launch_rollout.sh          # run the policy rollout (foreground; Ctrl-C stops)
#   ./launch_rollout.sh stop     # kill a running rollout
#
# Observations are local (head camera over the robot net, joint state on-box) and inference runs
# on the Thor GPU. The follower is the SOLE hardware writer -- omniteleop must be stopped. Config
# comes from rollout.env / connect.env / ../.env or the shell/CLI. See .docs/ROLLOUT.md.
#
# >>> SAFETY: drives a full-size humanoid autonomously from a trained policy. Keep the e-stop in
#     hand, clear the workspace, start near the episodes' initial pose, keep MAX_RELATIVE_TARGET
#     small until you trust the policy.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONNECT_SCRIPT="$SCRIPT_DIR/connect.sh"

source "$SCRIPT_DIR/_env.sh"
_load_env_file "$MODULE_ROOT/.env"
_load_env_file "$SCRIPT_DIR/connect.env"
_load_env_file "$SCRIPT_DIR/rollout.env"
source "$SCRIPT_DIR/_rollout.sh"

rollout_defaults

if [[ "${1:-}" == "stop" ]]; then
    stop_rollout
    exit 0
fi

rollout_preflight
# shellcheck disable=SC1090
source "$CONNECT_SCRIPT" local    # Jetson-local robot env (no tunnel; ROBOT_IP=127.0.0.1)
launch_head_camera
stop_rollout
build_rollout_cmd
print_rollout_banner
read -rp "-> Press Enter to START the autonomous rollout (Ctrl-C to stop)..."
echo "-> Running rollout in the foreground. Ctrl-C to stop."
exec "${ROLLOUT_CMD[@]}"
