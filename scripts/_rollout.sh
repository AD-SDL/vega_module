#!/usr/bin/env bash
# _rollout.sh -- shared logic for Jetson policy rollout. Source, do not execute.
# Requires SCRIPT_DIR + MODULE_ROOT set and _env.sh sourced. See .docs/ROLLOUT.md.

STALE_PATTERN="lerobot-rollout"
# Local writers that would fight the rollout for the joints (one hardware writer only).
OMNITELEOP_PATTERN="joycon_reader\.py|arm_reader\.py|command_processor\.py|robot_controller\.py|lerobot-record"
NANO_SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

rollout_defaults() {
    ROLLOUT_ENV="${ROLLOUT_ENV:-rollout}"
    POLICY_PATH="${POLICY_PATH:-acleary/act_box_pickup}"
    ROLLOUT_TASK="${ROLLOUT_TASK:-pick up the box}"
    FPS="${FPS:-20}"
    DURATION="${DURATION:-0}"
    DEVICE="${DEVICE:-cuda}"
    MAX_RELATIVE_TARGET="${MAX_RELATIVE_TARGET:-0.1}"   # SAFETY: per-step joint clamp; keep small
    WITH_HEAD_DEPTH="${WITH_HEAD_DEPTH:-false}"         # MUST match the policy's training features
    RETURN_TO_INITIAL="${RETURN_TO_INITIAL:-true}"
    DISPLAY_DATA="${DISPLAY_DATA:-false}"
    LAUNCH_HEAD_CAMERA="${LAUNCH_HEAD_CAMERA:-false}"
    NANO_USER="${NANO_USER:-dexmate-nano}"
    NANO_HOST="${NANO_HOST:-192.168.50.22}"
    NANO_PWD="${NANO_PWD:-hello-dex}"
    ROBOT_NAME="${ROBOT_NAME:-$(robot_name_from_env "$SCRIPT_DIR/connect.env")}"
    CONDA_SH="$HOME/miniconda3/etc/profile.d/conda.sh"
}

stop_rollout() {
    local pids
    pids=$(pgrep -f "$STALE_PATTERN" || true)
    if [[ -z "$pids" ]]; then echo "-> No rollout process running."; return; fi
    echo "-> Stopping rollout: $pids"
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    for _ in $(seq 1 10); do pgrep -f "$STALE_PATTERN" >/dev/null || break; sleep 0.5; done
    pids=$(pgrep -f "$STALE_PATTERN" || true)
    if [[ -n "$pids" ]]; then
        echo "-> Force-killing leftovers: $pids"
        # shellcheck disable=SC2086
        kill -KILL $pids 2>/dev/null || true
    fi
}

# Activate conda, verify imports / entrypoint / GPU, and refuse to run alongside a second writer.
rollout_preflight() {
    [[ -f "$CONDA_SH" ]] || { echo "-> ERROR: conda not found at $CONDA_SH" >&2; exit 1; }
    # shellcheck disable=SC1090
    source "$CONDA_SH"
    conda activate "$ROLLOUT_ENV" 2>/dev/null || {
        echo "-> ERROR: conda env '$ROLLOUT_ENV' not found. Create it per the setup notes." >&2; exit 1; }
    python -c "import lerobot, dexcontrol, dexcomm" 2>/dev/null || {
        echo "-> ERROR: env '$ROLLOUT_ENV' must have lerobot, dexcontrol, dexcomm importable." >&2; exit 1; }
    python -c "from lerobot.scripts.lerobot_rollout import main" 2>/dev/null || {
        echo "-> ERROR: this lerobot has no lerobot-rollout (src not installed / wrong copy)." >&2; exit 1; }
    if [[ "$DEVICE" == "cuda" ]]; then
        python -c "import torch,sys; sys.exit(0 if torch.cuda.is_available() else 1)" 2>/dev/null || {
            echo "-> ERROR: DEVICE=cuda but torch.cuda.is_available() is False in '$ROLLOUT_ENV'." >&2; exit 1; }
    fi
    if pgrep -f "$OMNITELEOP_PATTERN" >/dev/null; then
        echo "-> ERROR: a local writer (omniteleop / lerobot-record) is running on the Jetson." >&2
        echo "   A rollout would be a SECOND writer to the robot. Stop it first." >&2
        exit 1
    fi
}

# Start the Nano head camera (the policy's only required sensor; joint state is on-box). If
# LAUNCH_HEAD_CAMERA is false, assume it is already publishing and print how to start it by hand.
launch_head_camera() {
    if [[ "$LAUNCH_HEAD_CAMERA" == "true" ]]; then
        echo "-> Starting head camera on the Nano ($NANO_USER@$NANO_HOST) in the background..."
        if ! command -v sshpass >/dev/null 2>&1; then
            echo "   WARNING: sshpass not installed on the Jetson; start the Nano camera by hand." >&2
            return
        fi
        # shellcheck disable=SC2086
        nohup sshpass -p "$NANO_PWD" ssh $NANO_SSH_OPTS "$NANO_USER@$NANO_HOST" \
            "ulimit -n 65535; dexsensor launch --robot $ROBOT_NAME --sensor head_camera" \
            >/tmp/head_camera.log 2>&1 &
        echo "   head camera launching (log: /tmp/head_camera.log). Give it a few seconds."
        sleep 5
    else
        cat <<NOTE
-> LAUNCH_HEAD_CAMERA=false: assuming the Nano head camera is ALREADY publishing.
   If the rollout stalls waiting for observations, start it (separate terminal):
     sshpass -p '$NANO_PWD' ssh $NANO_SSH_OPTS $NANO_USER@$NANO_HOST \\
       'dexsensor launch --robot $ROBOT_NAME --sensor head_camera'
   (or re-run with LAUNCH_HEAD_CAMERA=true)
NOTE
    fi
}

# Build ROLLOUT_CMD[] (global array). End effectors are DexGrippers, gated by with_*_hand (the
# gripper is registered under the left_hand/right_hand component for upstream compat). No
# --teleop.* flags: a rollout has no teleoperator -- the policy produces the actions.
build_rollout_cmd() {
    ROLLOUT_CMD=(lerobot-rollout
      --policy.path="$POLICY_PATH"
      --robot.type=vega_1p_follower
      --robot.id=vega_1p
      --robot.use_external_commands=false
      --robot.with_left_hand=true
      --robot.with_right_hand=true
      --robot.max_relative_target="$MAX_RELATIVE_TARGET"
      --robot.with_head_camera_depth="$WITH_HEAD_DEPTH"
      --device="$DEVICE"
      --fps="$FPS"
      --duration="$DURATION"
      --task="$ROLLOUT_TASK"
      --return_to_initial_position="$RETURN_TO_INITIAL"
      --display_data="$DISPLAY_DATA")
}

print_rollout_banner() {
    cat <<EOF
-> READY TO DEPLOY POLICY (on the Jetson, GPU)
     policy      : $POLICY_PATH
     task        : "$ROLLOUT_TASK"
     device      : $DEVICE     fps: $FPS     duration: $DURATION (0 = until Ctrl-C)
     step clamp  : max_relative_target=$MAX_RELATIVE_TARGET
     head depth  : $WITH_HEAD_DEPTH  (must match the policy's training features)

   *** SAFETY CHECK ***
     - e-stop in hand and READY
     - workspace clear of people
     - robot near the pose your episodes began in
     - omniteleop / lerobot-record STOPPED on mj (mj: ./launch_teleop.sh remote stop)
     - step clamp small for the first runs
EOF
}
