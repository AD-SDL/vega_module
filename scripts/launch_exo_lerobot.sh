#!/usr/bin/env bash
#
# Launch (or stop) the exoskeleton teleop stack with LeRobot as the recorder.
#
# Same stack as launch_exo_teleop.sh, minus mcap_recorder.py: omniteleop still drives
# the robot (robot_controller.py, 100 Hz, ruckig + Butterworth + safety validator +
# JoyCon e-stop), while `lerobot-record` records a native LeRobot dataset directly.
# The LeRobot follower runs with use_external_commands=true, so it observes and records
# but never commands -- there is exactly one writer to the hardware, as before.
#
# This replaces the MCAP -> dexdata -> flatten_lerobot_features.py pipeline: the dataset
# comes out policy-trainable in one step. Note the joint layout is the follower's
# VEGA_JOINTS order (left_arm, right_arm, head, torso, left_hand, right_hand), which
# differs from POSITION_GROUPS in flatten_lerobot_features.py -- episodes recorded here
# are NOT layout-compatible with previously exported ones.
#
#   ./launch_exo_lerobot.sh                 # launch the full stack, then record
#   ./launch_exo_lerobot.sh record [REPO]   # stack already up: SKIP sensors + omniteleop
#                                           #   + calibration, start a fresh lerobot-record
#                                           #   only. Optional REPO overrides DATASET_REPO_ID
#                                           #   (give a NEW unique one per session). Use this
#                                           #   to record back-to-back sessions without
#                                           #   re-doing sensors/calibration.
#   ./launch_exo_lerobot.sh stop            # kill all teleop processes and sensors
#
# Optional env vars (or set them in ../.env):
#   DATASET_REPO_ID           dataset to write             (default local/vega_exo)
#   DATASET_TASK              task description string      (default "teleoperation")
#   NUM_EPISODES              episodes to record           (default 10)
#   EPISODE_TIME_S            seconds per episode          (default 60)
#   RESET_TIME_S              seconds between episodes     (default 15)
#   FPS                       record rate                  (default 20, = command_rate)
#   PUSH_TO_HUB               push the dataset to HF Hub   (default false)
#   NO_STAMP                  keep repo_id verbatim, no    (default true; folder ==
#                             _YYYYMMDD_HHMMSS timestamp    DATASET_REPO_ID exactly)
#   MAX_COMMAND_AGE_S         teleop staleness tolerance   (default 2.0; see note below)
#   STREAMING_ENCODING        encode video during record   (default false; see note below)
#   ENCODER_THREADS           threads for streaming encode (default 2)
#   NUM_IMAGE_WRITER_PROCS    frame-writer subprocesses    (default 4; only used when streaming off)
#   RGB_VCODEC                rgb encoder codec            (default h264; not nvenc/av1 here)
#   LEROBOT_VENV_PATH         venv holding BOTH lerobot and dexcontrol (default VENV_PATH)
#   EXO_DEV_PORT              serial port for the exo      (default /dev/ttyUSB0)
#   VENV_PATH                 python venv to activate      (default ~/venvs/dexmate)
#   LAUNCH_SENSORS            true to launch sensors       (default true)
#   LAUNCH_TELEMETRY_VIEWER   true to open the viewer      (default false)
#   WITH_CHASSIS              record mobile base action+   (default true; set on both
#                             proprio                       --robot and --teleop)
#   WITH_RIGHT_WRIST_CAMERA   record right_wrist_camera    (default true; ZED X One, Nano)
#   WITH_BASE_FRONT_CAMERA    record base_front_camera     (default true)
#   WITH_BASE_BACK_CAMERA     record base_back_camera      (default false)
#   WITH_HEAD_DEPTH           record head depth stream     (default false; heavy encoder)
#   EPISODE_CONTROL           tty (keyboard) or joycon     (default tty)
#   EPISODE_BTN_NEXT          joycon btn -> next episode   (default left_right)
#   EPISODE_BTN_RERECORD      joycon btn -> re-record      (default left_left)
#   EPISODE_BTN_STOP          joycon btn -> stop run       (default left_down)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ssh options for the Nano hop (via the Jetson): a first-time or stale host-key
# entry makes ssh refuse password auth, so skip known_hosts entirely.
NANO_SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

# --- Load environment from ../.env (does not override already-set vars) ---------
# Loaded before the `stop` command so it has the robot/Nano credentials needed
# to reach and kill the remote sensors.
ENV_FILE="$MODULE_ROOT/.env"
if [[ -f "$ENV_FILE" ]]; then
    echo "-> Loading environment from $ENV_FILE"
    # `|| [[ -n "$key" ]]` processes a final line that has no trailing newline
    # (otherwise the last var in .env is silently dropped).
    while IFS='=' read -r key value || [[ -n "$key" ]]; do
        [[ -z "$key" || "$key" == \#* ]] && continue
        [[ -z "${!key+x}" ]] && export "$key=$value"
    done < "$ENV_FILE"
fi

# The processes this script launches (matched by their .py filenames, plus the LeRobot
# CLI); used for both the `stop` command and the pre-launch stale cleanup.
STALE_PATTERN="joycon_reader\.py|arm_reader\.py|command_processor\.py|robot_controller\.py|telemetry_viewer\.py|lerobot-record"

stop_teleop() {
    local pids
    pids=$(pgrep -f "$STALE_PATTERN" || true)
    if [[ -z "$pids" ]]; then
        echo "-> No teleop processes running."
        return
    fi
    echo "-> Stopping teleop processes: $pids"
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    for _ in $(seq 1 10); do
        pgrep -f "$STALE_PATTERN" >/dev/null || break
        sleep 0.5
    done
    pids=$(pgrep -f "$STALE_PATTERN" || true)
    if [[ -n "$pids" ]]; then
        echo "-> Force-killing leftovers: $pids"
        # shellcheck disable=SC2086
        kill -KILL $pids 2>/dev/null || true
    fi
}

# Kill the sensors: the dexsensor binaries on the Jetson and the Nano, plus the
# local ssh terminals that launched them. `pkill -x dexsensor` matches the binary
# by name (not the ssh wrapper, whose command line also contains "dexsensor").
stop_sensors() {
    echo "-> Stopping sensors..."
    if [[ -n "${VEGA_USER:-}" && -n "${VEGA_HOST:-}" ]]; then
        local vega="$VEGA_USER@$VEGA_HOST"
        ssh -o ConnectTimeout=8 "$vega" 'pkill -x dexsensor' 2>/dev/null || true
        if [[ -n "${NANO_USER:-}" && -n "${NANO_HOST:-}" && -n "${NANO_PWD:-}" ]]; then
            ssh -o ConnectTimeout=8 "$vega" \
                "sshpass -p '$NANO_PWD' ssh $NANO_SSH_OPTS $NANO_USER@$NANO_HOST 'pkill -x dexsensor'" \
                2>/dev/null || true
        fi
    fi
    # Close the local sensor terminals (their command line contains "dexsensor launch").
    pkill -f 'dexsensor launch' 2>/dev/null || true
}

if [[ "${1:-}" == "stop" ]]; then
    stop_teleop
    stop_sensors
    exit 0
fi

# record-only mode: the sensors + omniteleop stack are already up from a previous
# run, so skip launching (and skip killing) them and go straight to a fresh
# lerobot-record. Lets you start a new recording session back-to-back without
# re-doing sensors and exoskeleton calibration. An optional 2nd arg overrides
# DATASET_REPO_ID -- you must give a NEW unique one per session (NO_STAMP=true).
RECORD_ONLY=false
if [[ "${1:-}" == "record" || "${1:-}" == "record-only" ]]; then
    RECORD_ONLY=true
    CLI_REPO_ID="${2:-}"
fi

# --- Configuration ------------------------------------------------------------
EXO_DEV_PORT="${EXO_DEV_PORT:-/dev/ttyUSB0}"
VENV_PATH="${VENV_PATH:-$HOME/venvs/dexmate}"
LAUNCH_SENSORS="${LAUNCH_SENSORS:-true}"
LAUNCH_TELEMETRY_VIEWER="${LAUNCH_TELEMETRY_VIEWER:-false}"

# LeRobot needs dexcontrol (for observations) and dexcomm (for the teleoperator's zenoh
# subscription) in the same interpreter, so by default it shares the teleop venv. Point
# this elsewhere only if that venv also has lerobot installed from the vega_1p branch.
LEROBOT_VENV_PATH="${LEROBOT_VENV_PATH:-$VENV_PATH}"

# New base-aware schema (chassis + base cameras): default base name differs from the
# stationary local/vega_exo so a fresh run never lands on an old stationary dataset dir.
# Still give a UNIQUE repo_id per session (NO_STAMP=true; reusing one errors).
DATASET_REPO_ID="${DATASET_REPO_ID:-local/vega_exo_base}"
# In record-only mode a 2nd CLI arg (if given) wins over env/.env, so you can name
# the new session inline: ./launch_exo_lerobot.sh record local/pickup_box_from_table_s04
[[ -n "${CLI_REPO_ID:-}" ]] && DATASET_REPO_ID="$CLI_REPO_ID"
DATASET_TASK="${DATASET_TASK:-teleoperation}"
NUM_EPISODES="${NUM_EPISODES:-10}"
EPISODE_TIME_S="${EPISODE_TIME_S:-60}"
RESET_TIME_S="${RESET_TIME_S:-15}"
# 20 Hz matches omniteleop's rates.command_rate -- recording faster only duplicates
# frames, since command_processor publishes no more often than that.
FPS="${FPS:-20}"
# lerobot-record pushes to the HF Hub by default, which fails for a local repo_id.
PUSH_TO_HUB="${PUSH_TO_HUB:-false}"
# By default lerobot appends a _YYYYMMDD_HHMMSS tag to repo_id at CREATE time
# (DatasetRecordConfig.stamp_repo_id), so each run is a fresh dataset dir and a
# re-run never clobbers the last one. We pin no_stamp=true so the on-disk folder
# is EXACTLY $DATASET_REPO_ID -- required for the per-session naming scheme that
# aggregate_sessions.py discovers (local/<base>_s01, _s02, ...). Trade-off: you
# must now give a UNIQUE DATASET_REPO_ID per session yourself; reusing one errors
# (LeRobotDataset.create refuses an existing dir). To append instead, run
# lerobot-record --resume=true against that repo_id by hand (not wired here). Set
# NO_STAMP=false to restore lerobot's auto-timestamping.
NO_STAMP="${NO_STAMP:-true}"

# VegaExoJoycon.is_connected is a freshness check: it goes false when no
# robot/safe_commands message has arrived within max_command_age_s, and
# get_action() then RAISES, tearing down the whole recording. The 0.5s library
# default is too tight under CPU starvation -- a single stale window kills a long
# episode. 2.0s rides out transient hiccups while still catching a truly dead
# command_processor within a couple of seconds.
MAX_COMMAND_AGE_S="${MAX_COMMAND_AGE_S:-2.0}"

# Encoding/writing knobs to keep the record loop near the target FPS. A starved
# loop is what makes commands go stale (see MAX_COMMAND_AGE_S), so these two
# problems share a fix.
#
# STREAMING_ENCODING is DELIBERATELY off (lerobot's own default). When on, the
# video encoder runs INSIDE the record-loop process in per-camera threads, and
# each frame does PIL->YUV + full-frame stats holding the GIL -- so two camera
# threads plus the loop contend for one GIL and add_frame blocks ~100ms/camera on
# a full queue, collapsing to 2-16 Hz. Switching the codec does NOT fix this
# (only the C encode() releases the GIL, not the Python part). Off, add_frame just
# hands frames to AsyncImageWriter SUBPROCESSES (fast PNG, off the loop, across
# cores) and each episode is batch-encoded in parallel at its end, during the
# reset pause. Cost: temp PNGs on disk during a take (~2400/episode for 2 cams at
# 60s/20Hz) and a short encode stall per episode -- both cleaned up automatically.
# NUM_IMAGE_WRITER_PROCS ONLY matters in this (non-streaming) mode.
STREAMING_ENCODING="${STREAMING_ENCODING:-false}"
ENCODER_THREADS="${ENCODER_THREADS:-2}"
NUM_IMAGE_WRITER_PROCS="${NUM_IMAGE_WRITER_PROCS:-4}"
# h264 (software H.264 via libx264) is pinned. NOTE: lerobot's valid vcodec names
# are h264/hevc/libsvtav1/libaom-av1/auto/<hw> -- "libx264" is REJECTED with a
# ValueError, use "h264". `auto` picks h264_nvenc, whose avcodec_open2 fails with
# "Operation not permitted" here (no usable NVENC session). libsvtav1 (software
# AV1) is an offline codec -- far too slow for live capture: it can't drain the
# streaming-encode queue at 20 Hz for two HD RGB streams, so add_frame blocks and
# the record loop collapses to a 2-16 Hz sawtooth. h264 encodes the same frames
# ~10-50x faster on CPU. Set RGB_VCODEC=h264_nvenc only once GPU encode is fixed;
# do NOT go back to libsvtav1 on this box.
RGB_VCODEC="${RGB_VCODEC:-h264}"

# Head depth (with_head_camera_depth; now defaults False for the wrist-cam dataset) is
# encoded LOSSLESS x265 (~32 Mbit/s) -- by far the heaviest encoder. When it can't
# keep up its queue fills and the record loop blocks on the enqueue, which is what
# makes the loop Hz sawtooth between ~2 and ~19 Hz ("Encoder queue full for
# observation.images.head_camera_depth"). Set WITH_HEAD_DEPTH=false to drop the depth
# stream entirely and hold a steady 20 Hz -- do that when the dataset does not need
# depth. NOTE: this is the LeRobot follower's flag; omniteleop's own head_left_depth
# toggle governs only omniteleop's MCAP recorder, not lerobot-record.
WITH_HEAD_DEPTH="${WITH_HEAD_DEPTH:-false}"

# Mobile-base recording (this script's purpose). WITH_CHASSIS records the base action
# (base.vx/vy/wz from the teleop) + chassis proprio (steer angles + wheel velocities) in
# observation.state, and is set on BOTH --robot and --teleop so their action schemas match
# (check_exo_lerobot_contract.py enforces this). The two base cameras are the subset chosen
# after the rate spike (back clears 20 Hz comfortably; front is lighting-dependent). Set any
# of these false to fall back toward the stationary schema. NOTE: enabling/disabling any of
# them changes the recorded feature vector -- do not mix runs into one dataset.
WITH_CHASSIS="${WITH_CHASSIS:-true}"
WITH_BASE_BACK_CAMERA="${WITH_BASE_BACK_CAMERA:-false}"
WITH_BASE_FRONT_CAMERA="${WITH_BASE_FRONT_CAMERA:-true}"

# Right wrist camera (ZED X One on the arm, published by the Nano alongside head_camera,
# GMSL port 2, SVGA 960x600). Enabling records observation.images.right_wrist_camera AND
# adds it to the Nano dexsensor --sensor launch. Changes the feature vector -> new dataset.
WITH_RIGHT_WRIST_CAMERA="${WITH_RIGHT_WRIST_CAMERA:-true}"

# Episode control backend. "tty" is lerobot's keyboard listener (arrows/n/r/q in the
# recorder window). "joycon" drives the same next/re-record/stop actions from the exo
# JoyCon over zenoh -- headless, no focused terminal needed. The three EPISODE_BTN_*
# values map an action to a <side>_<button>; edit one line to move an action. lerobot
# reads these from its own environment, so they are prepended to the recorder command
# below (gnome-terminal does not inherit this shell's env). See
# .docs/JOYCON_EPISODE_CONTROL.md.
EPISODE_CONTROL="${EPISODE_CONTROL:-tty}"
EPISODE_BTN_NEXT="${EPISODE_BTN_NEXT:-left_right}"
EPISODE_BTN_RERECORD="${EPISODE_BTN_RERECORD:-left_left}"
EPISODE_BTN_STOP="${EPISODE_BTN_STOP:-left_down}"

# --- Resolve the omniteleop repo root -----------------------------------------
find_repo_root() {
    local dir="$1"
    while [[ "$dir" != "/" ]]; do
        if [[ -d "$dir/.git" || -f "$dir/pyproject.toml" || -f "$dir/setup.py" ]]; then
            echo "$dir"; return 0
        fi
        dir="$(dirname "$dir")"
    done
    return 1
}

# Prefer the installed omniteleop location (editable install in the venv), since
# that is the code the components actually run. Fall back to probing on disk.
OMNITELEOP_ROOT=""
PKG_DIR="$("$VENV_PATH/bin/python" -c "import omniteleop, os; print(os.path.realpath(os.path.dirname(omniteleop.__file__)))" 2>/dev/null || true)"
[[ -n "$PKG_DIR" ]] && OMNITELEOP_ROOT="$(find_repo_root "$PKG_DIR" || true)"

if [[ -z "$OMNITELEOP_ROOT" || ! -d "$OMNITELEOP_ROOT/src/omniteleop" ]]; then
    OMNITELEOP_ROOT=""
    for candidate in /home/rpl/humanoids/omniteleop "$MODULE_ROOT/../omniteleop" "$MODULE_ROOT/../Vega/omniteleop"; do
        [[ -d "$candidate/src/omniteleop" ]] && { OMNITELEOP_ROOT="$(cd "$candidate" && pwd)"; break; }
    done
fi

# Only fatal for a full launch -- record-only never starts omniteleop, so it does
# not need the repo root (the stack is already running).
if [[ -z "$OMNITELEOP_ROOT" && "$RECORD_ONLY" != "true" ]]; then
    echo "-> ERROR: could not locate the omniteleop repo (no src/omniteleop found)." >&2
    exit 1
fi
[[ -n "$OMNITELEOP_ROOT" ]] && echo "-> omniteleop repo root: $OMNITELEOP_ROOT"

LAB_CONNECT_SCRIPT="$SCRIPT_DIR/lab_connect.sh"

# Fail early rather than after the operator has aligned the exoskeleton: a LeRobot
# without dexcontrol, or a lerobot too old to know the Vega, wastes a whole setup cycle.
if ! "$LEROBOT_VENV_PATH/bin/python" -c "import lerobot, dexcontrol, dexcomm" 2>/dev/null; then
    echo "-> ERROR: $LEROBOT_VENV_PATH must have lerobot, dexcontrol and dexcomm importable." >&2
    echo "   Install the vega_1p branch of lerobot into the teleop venv:" >&2
    echo "     source $VENV_PATH/bin/activate && uv pip install -e /path/to/lerobot" >&2
    exit 1
fi
if ! "$LEROBOT_VENV_PATH/bin/python" -c "from lerobot.teleoperators.vega_exo_joycon import VegaExoJoycon" 2>/dev/null; then
    echo "-> ERROR: this lerobot has no vega_exo_joycon teleoperator (wrong branch?)." >&2
    exit 1
fi

# Robot namespace prefix for all Zenoh topics. dexcomm nodes prefix topics with
# this (falling back to the ROBOT_NAME env var); the teleoperator subscribes under
# it, so any remote sensor publisher must use the same value or its topics are
# invisible. Sourced from lab_connect.sh to avoid duplicating the robot name.
ROBOT_NAME="${ROBOT_NAME:-$(sed -n 's/^export ROBOT_NAME="\?\([^"]*\)"\?.*/\1/p' "$LAB_CONNECT_SCRIPT" | head -1)}"

# Requires a passwordless sudoers rule for this exact chmod command, e.g.:
#   <your_username> ALL=(ALL) NOPASSWD: /usr/bin/chmod 666 /dev/ttyUSB0
SETUP="sudo chmod 666 $EXO_DEV_PORT && source \"$VENV_PATH/bin/activate\" && source \"$LAB_CONNECT_SCRIPT\" && cd \"$OMNITELEOP_ROOT\""
# LeRobot needs the same robot env (ROBOT_NAME, ZENOH_CONFIG, the tunnel) but not the
# exo serial port or the omniteleop working directory.
LEROBOT_SETUP="source \"$LEROBOT_VENV_PATH/bin/activate\" && source \"$LAB_CONNECT_SCRIPT\""

# --- Optionally launch sensors (Jetson + Nano) --------------------------------
# Skipped in record-only: the sensors are already publishing from the prior run.
if [[ "$LAUNCH_SENSORS" == "true" && "$RECORD_ONLY" != "true" ]]; then
    VEGA_SSH="${VEGA_USER}@${VEGA_HOST}"
    NANO_SSH="${NANO_USER}@${NANO_HOST}"
    # Non-interactive ssh doesn't source ~/.bashrc, so conda must be initialized
    # explicitly before activating the dexcontrol env on the Jetson.
    # Base USB surround cameras recorded by the follower (subset: back + front). The
    # lidars still launch for the omniteleop/MCAP side but are NOT recorded by lerobot
    # (deferred). Sensor names match the dexbot_utils fork's Vega1pConfig.sensors and the
    # follower's --robot.with_base_*_camera flags below.
    # --robot $ROBOT_NAME is REQUIRED: the non-interactive conda shell on the Jetson has no
    # ROBOT_NAME env, so dexsensor would publish under the "default" namespace (bare
    # 'sensors/base_*_camera/rgb') and the follower -- which subscribes under
    # '$ROBOT_NAME/sensors/...' -- would get zero frames and abort at connect() with
    # "initialized but not delivering data". Same reason the head launch below needs it.
    # ulimit -n 65535: raise the fd limit so dexsensor's Zenoh transport doesn't exhaust
    # the 16384 soft limit over long sessions ("received corrupt message"/"Connection
    # reset by peer" + "Hint: increase the system open file limit"). 65535 is the Jetson's
    # existing hard cap, so no root needed. See jetson-base-sensor-fd-limit memory.
    # Camera --sensor list derived from the with_* flags so what the Nano/Jetson PUBLISH
    # matches what LeRobot RECORDS: enabling a cam that isn't published -> connect() fails
    # ("not delivering data"); publishing one that isn't recorded -> wasted load. Lidars are
    # not follower observations, so they're kept verbatim.
    BASE_CAM_SENSORS=""
    [[ "$WITH_BASE_FRONT_CAMERA" == "true" ]] && BASE_CAM_SENSORS+=" --sensor base_front_camera"
    [[ "$WITH_BASE_BACK_CAMERA"  == "true" ]] && BASE_CAM_SENSORS+=" --sensor base_back_camera"
    BASE_SENSOR_CMD="ssh -t $VEGA_SSH \"ulimit -n 65535 && source ~/miniconda3/etc/profile.d/conda.sh && conda activate dexcontrol && dexsensor launch --robot $ROBOT_NAME$BASE_CAM_SENSORS --sensor lidar_3d_front --sensor lidar_3d_back\""
    # Head camera is on the Nano, reached via the Jetson. The Nano has no
    # ROBOT_NAME env, so dexsensor would publish under the "default" namespace and
    # the follower (which subscribes under $ROBOT_NAME) never sees it; --robot
    # forces the right namespace.
    # Nano publishes head_camera (+ right wrist, when enabled -- ZED X One on GMSL port 2,
    # same host as the head cam).
    NANO_SENSORS="--sensor head_camera"
    [[ "$WITH_RIGHT_WRIST_CAMERA" == "true" ]] && NANO_SENSORS+=" --sensor right_wrist_camera"
    HEAD_SENSOR_CMD="ssh -t $VEGA_SSH \"sshpass -p '$NANO_PWD' ssh -t $NANO_SSH_OPTS $NANO_SSH 'ulimit -n 65535; dexsensor launch --robot $ROBOT_NAME $NANO_SENSORS'\""

    echo "-> Launching sensors on the Jetson and Nano..."
    gnome-terminal --window --title="base_sensors" -- bash -c "$BASE_SENSOR_CMD; exec bash"
    gnome-terminal --window --title="head_camera" -- bash -c "$HEAD_SENSOR_CMD; exec bash"
    read -rp "-> Check sensors are running, then press Enter to continue..."
fi

# --- Launch the omniteleop stack (skipped in record-only) ---------------------
if [[ "$RECORD_ONLY" != "true" ]]; then
    # --- Build the teleop component list --------------------------------------
    # mcap_recorder.py is deliberately absent: lerobot-record is the recorder here.
    OMNITELEOP_CMDS=(
        "python src/omniteleop/leader/joycon_reader.py"
        "python src/omniteleop/leader/arm_reader.py"
        "python src/omniteleop/follower/command_processor.py"
        "python src/omniteleop/follower/robot_controller.py --interpolation-method linear"
    )
    if [[ "$LAUNCH_TELEMETRY_VIEWER" == "true" ]]; then
        OMNITELEOP_CMDS+=("python src/omniteleop/tools/telemetry_viewer.py")
    fi

    # --- Clean up any stale processes, then launch ----------------------------
    # Each component opens in its own window.
    stop_teleop
    read -rp "-> Get into default position to calibrate exoskeleton, then press Enter to launch..."

    for cmd in "${OMNITELEOP_CMDS[@]}"; do
        title="$(basename "$(echo "$cmd" | awk '{print $2}')")"
        gnome-terminal --window --title="$title" -- bash -c "$SETUP && $cmd; exec bash"
    done
else
    # record-only: the sensors + omniteleop stack are already running from a prior
    # launch. Do NOT stop_teleop (it would kill the live stack via STALE_PATTERN,
    # which includes robot_controller) and do NOT relaunch anything -- just start a
    # fresh recorder below. Guard against the two footguns first.
    echo "-> record-only: reusing the sensors + omniteleop stack already running."
    if pgrep -f "lerobot-record" >/dev/null; then
        echo "-> ERROR: a lerobot-record process is still running. Finish it first (Esc in" >&2
        echo "   its window and let it finalize) before starting a new session, or you'll" >&2
        echo "   record two datasets at once." >&2
        exit 1
    fi
    if ! pgrep -f "command_processor\.py" >/dev/null || ! pgrep -f "robot_controller\.py" >/dev/null; then
        echo "-> WARNING: command_processor.py / robot_controller.py not detected -- the" >&2
        echo "   omniteleop stack may be down. record-only does not launch it; re-run without" >&2
        echo "   'record' to bring up the full stack if the recorder can't connect." >&2
    fi
fi

# --- LeRobot recorder ---------------------------------------------------------
# use_external_commands=true: robot_controller owns the hardware, so send_action()
# records the exo target without issuing a competing setpoint.
# max_relative_target=null: the clamp only shapes commands we are not sending.
# End effectors are DexGrippers (F5D6 hands retired by Dexmate; ROBOT_CONFIG=vega_1p_gripper
# in lab_connect.sh). with_left_hand/with_right_hand must mirror between the follower
# (--robot.*) and the teleoperator (--teleop.*); they gate the left_hand/right_hand component
# ("hand" == the gripper; kept under that key for upstream dexcontrol/omniteleop compat). The
# gripper joints (L_gripper_j1/R_gripper_j1) are recorded into the feature vector.
LEROBOT_CMD="EPISODE_CONTROL=$EPISODE_CONTROL \
  EPISODE_BTN_NEXT=$EPISODE_BTN_NEXT \
  EPISODE_BTN_RERECORD=$EPISODE_BTN_RERECORD \
  EPISODE_BTN_STOP=$EPISODE_BTN_STOP \
  lerobot-record \
  --robot.type=vega_1p_follower \
  --robot.id=vega_1p \
  --robot.use_external_commands=true \
  --robot.with_left_hand=true \
  --robot.with_right_hand=true \
  --robot.max_relative_target=null \
  --robot.with_head_camera_depth=$WITH_HEAD_DEPTH \
  --robot.with_chassis=$WITH_CHASSIS \
  --robot.with_base_back_camera=$WITH_BASE_BACK_CAMERA \
  --robot.with_base_front_camera=$WITH_BASE_FRONT_CAMERA \
  --robot.with_right_wrist_camera=$WITH_RIGHT_WRIST_CAMERA \
  --teleop.type=vega_exo_joycon \
  --teleop.id=exo \
  --teleop.with_left_hand=true \
  --teleop.with_right_hand=true \
  --teleop.with_chassis=$WITH_CHASSIS \
  --teleop.max_command_age_s=$MAX_COMMAND_AGE_S \
  --dataset.repo_id=$DATASET_REPO_ID \
  --dataset.no_stamp=$NO_STAMP \
  --dataset.single_task=\"$DATASET_TASK\" \
  --dataset.num_episodes=$NUM_EPISODES \
  --dataset.episode_time_s=$EPISODE_TIME_S \
  --dataset.reset_time_s=$RESET_TIME_S \
  --dataset.fps=$FPS \
  --dataset.push_to_hub=$PUSH_TO_HUB \
  --dataset.streaming_encoding=$STREAMING_ENCODING \
  --dataset.encoder_threads=$ENCODER_THREADS \
  --dataset.num_image_writer_processes=$NUM_IMAGE_WRITER_PROCS \
  --dataset.rgb_encoder.vcodec=$RGB_VCODEC"

echo "-> Waiting for the teleop stack to come up before starting the recorder..."
echo "   The teleoperator blocks until command_processor publishes, which needs the exo"
echo "   aligned with the robot and the JoyCon e-stop released."
read -rp "-> Press Enter to start lerobot-record (writing to $DATASET_REPO_ID)..."

gnome-terminal --window --title="lerobot-record" -- bash -c "$LEROBOT_SETUP && $LEROBOT_CMD; exec bash"

echo "-> Launched. Stop with: $0 stop"
echo "   Stop LeRobot before the omniteleop stack: its dexcontrol.Robot.shutdown()"
echo "   issues component stop() calls on hardware that robot_controller is still driving."
