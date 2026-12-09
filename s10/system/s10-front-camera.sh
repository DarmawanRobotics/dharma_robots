#!/bin/bash
# The S10 front camera as ROS images for Dharma's tag detector, run by s10-front-camera.service
# (README, S10 tags). gscam reads MediaMTX path video4 on the AOS (camera/front_gscam.yaml) and
# publishes /s10/front_camera/image_raw (mono8 896x576, 3 a second) and its camera_info.
#
# CALIBRATION is the camera_info YAML of the 1024x576 stream, as the PC calibration tool writes
# it. It is cropped here like the image (CROP px off each side: cx moves, the width shrinks) into
# the runtime directory, and gscam publishes that. Without a calibration gscam would publish a
# camera_info with a zero camera matrix, so the camera does not start at all.
#
# gscam waits forever, publishing nothing, on a stream that is not there (measured with a closed
# port), so it starts only once MediaMTX answers DESCRIBE of the path with 200: at boot the AOS
# can come up after the NOS.
#
# Exit 78 (EX_CONFIG; the unit does not restart): gscam missing, no calibration or an unusable
# one. Exit 1 (restarted): the stream did not answer within RTSP_WAIT_SEC.
# Tests: GSCAM, ROS_SETUP, CALIBRATION, RTSP_HOST, RTSP_PORT, RTSP_PATH, RTSP_WAIT_SEC can be set.

GSCAM=${GSCAM:-/opt/ros/jazzy/lib/gscam/gscam_node}
ROS_SETUP=${ROS_SETUP:-/opt/ros/jazzy/setup.bash}
CALIBRATION=${CALIBRATION:-$HOME/.dharma/camera/front_camera.yaml}
RTSP_HOST=${RTSP_HOST:-10.21.33.103} # the AOS's MediaMTX, as in camera/front_gscam.yaml
RTSP_PORT=${RTSP_PORT:-8554}
RTSP_PATH=${RTSP_PATH:-video4}
RTSP_WAIT_SEC=${RTSP_WAIT_SEC:-120}
WIDTH=1024 HEIGHT=576 CROP=64       # the stream, and videocrop left/right of front_gscam.yaml

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) # the robot config folder
out_dir=${RUNTIME_DIRECTORY:-$(mktemp -d)}             # the unit's RuntimeDirectory
cropped=$out_dir/front_camera.yaml

refuse() {
  echo "s10-front-camera: $*" >&2
  exit 78
}

[ -x "$GSCAM" ] || refuse "no $GSCAM: install ros-jazzy-gscam (README, S10 tags)"
[ -r "$CALIBRATION" ] || refuse "no calibration at $CALIBRATION (README, S10 tags)"

# The calibration cropped like the image; refused unless it is a plumb_bob or rational_polynomial
# calibration of exactly WIDTHxHEIGHT (another size or a fisheye model would misplace every tag).
problem=$(python3 - "$CALIBRATION" "$cropped" "$WIDTH" "$HEIGHT" "$CROP" 2>&1 <<'EOF'
import sys

import yaml

source, target, width, height, crop = sys.argv[1], sys.argv[2], *map(int, sys.argv[3:])
try:
    with open(source) as f:
        c = yaml.safe_load(f)
    k, p = c['camera_matrix']['data'], c['projection_matrix']['data']
    size = (int(c['image_width']), int(c['image_height']))
    model = c.get('distortion_model')
except (OSError, yaml.YAMLError, KeyError, TypeError, ValueError) as error:
    sys.exit(f'{source} is not a camera_info YAML: {error}')
if size != (width, height):
    sys.exit(f'{source} is for {size[0]}x{size[1]}, not the {width}x{height} stream')
if model not in ('plumb_bob', 'rational_polynomial'):
    sys.exit(f'{source}: distortion_model {model!r}, use plumb_bob or rational_polynomial')
if len(k) != 9 or len(p) != 12 or not (k[0] > 0 and k[4] > 0):
    sys.exit(f'{source}: no camera matrix (fx, fy must be positive)')
c['image_width'] = width - 2 * crop
k[2] -= crop  # cx of the camera matrix
p[2] -= crop  # cx of the projection matrix
with open(target, 'w') as f:
    yaml.safe_dump(c, f, default_flow_style=None, sort_keys=False)
EOF
) || refuse "$problem"

# Succeed when the server answers DESCRIBE of the path with 200 (an on-demand source starts and
# answers within MediaMTX's 10 s start timeout)
stream_ready() {
  # shellcheck disable=SC2016 # $1-$3 are the inner shell's arguments
  timeout 15 bash -c '
    exec 3<>"/dev/tcp/$1/$2" || exit 1
    printf "DESCRIBE rtsp://%s:%s/%s RTSP/1.0\r\nCSeq: 1\r\nAccept: application/sdp\r\n\r\n" \
      "$1" "$2" "$3" >&3
    read -r -t 12 status <&3 && [[ $status == "RTSP/1.0 200"* ]]
  ' _ "$RTSP_HOST" "$RTSP_PORT" "$RTSP_PATH" 2>/dev/null
}

deadline=$((SECONDS + RTSP_WAIT_SEC))
until stream_ready; do
  if ((SECONDS >= deadline)); then
    echo "s10-front-camera: rtsp://$RTSP_HOST:$RTSP_PORT/$RTSP_PATH not ready after" \
      "${RTSP_WAIT_SEC} s" >&2
    exit 1
  fi
  sleep 2
done

# shellcheck disable=SC1090
source "$ROS_SETUP"
exec "$GSCAM" --ros-args -r __ns:=/s10/front_camera -r __node:=front_camera \
  -r camera/image_raw:=image_raw -r camera/camera_info:=camera_info \
  --params-file "$here/camera/front_gscam.yaml" -p "camera_info_url:=file://$cropped"
