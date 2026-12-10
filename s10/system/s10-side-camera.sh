#!/bin/bash
# An S10 side camera as ROS images for the side-camera obstacle node (shadow mode), run by
# s10-side-camera@left.service and s10-side-camera@right.service: s10-side-camera.sh SIDE.
# gscam reads MediaMTX path video2 (left) or video6 (right) on the AOS (camera/SIDE_gscam.yaml),
# decodes on the hardware decoder and publishes /s10/SIDE_camera/image_raw (rgb8 512x288, 3 a
# second) and its camera_info.
#
# CALIBRATION is the camera_info YAML of the 1024x576 stream, as the PC calibration tool writes
# it (~/.dharma/camera/SIDE_camera.yaml). It is scaled here like the image (by SCALE, about pixel
# centres) into the runtime directory, and gscam publishes that. Without a calibration gscam
# would publish a camera_info with a zero camera matrix, so the camera does not start at all.
#
# gscam waits forever, publishing nothing, on a stream that is not there, so it starts only once
# MediaMTX answers DESCRIBE of the path with 200 (as s10-front-camera.sh).
#
# Exit 78 (EX_CONFIG; the unit does not restart): no or a wrong SIDE, gscam missing, no
# calibration or an unusable one. Exit 1 (restarted): the stream did not answer within
# RTSP_WAIT_SEC. Tests: GSCAM, ROS_SETUP, CALIBRATION, RTSP_HOST, RTSP_PORT, RTSP_PATH,
# RTSP_WAIT_SEC can be set.

side=${1:-}
case $side in
left) default_path=video2 ;;
right) default_path=video6 ;;
*)
  echo "s10-side-camera: usage: s10-side-camera.sh left|right (got '$side')" >&2
  exit 78
  ;;
esac

GSCAM=${GSCAM:-/opt/ros/jazzy/lib/gscam/gscam_node}
ROS_SETUP=${ROS_SETUP:-/opt/ros/jazzy/setup.bash}
CALIBRATION=${CALIBRATION:-$HOME/.dharma/camera/${side}_camera.yaml}
RTSP_HOST=${RTSP_HOST:-10.21.33.103} # the AOS's MediaMTX, as in camera/SIDE_gscam.yaml
RTSP_PORT=${RTSP_PORT:-8554}
RTSP_PATH=${RTSP_PATH:-$default_path}
RTSP_WAIT_SEC=${RTSP_WAIT_SEC:-120}
WIDTH=1024 HEIGHT=576 SCALE=2 # the stream, and the videoscale of SIDE_gscam.yaml (512x288)

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) # the robot config folder
out_dir=${RUNTIME_DIRECTORY:-$(mktemp -d)}             # the unit's RuntimeDirectory
scaled=$out_dir/${side}_camera.yaml

refuse() {
  echo "s10-side-camera: $*" >&2
  exit 78
}

[ -x "$GSCAM" ] || refuse "no $GSCAM: install ros-jazzy-gscam (README, S10 tags)"
[ -r "$CALIBRATION" ] || refuse "no calibration at $CALIBRATION"

# The calibration scaled like the image; refused unless it is a plumb_bob or rational_polynomial
# calibration of exactly WIDTHxHEIGHT. Pixel centres stay pixel centres: c' = (c + 0.5) / s - 0.5.
problem=$(python3 - "$CALIBRATION" "$scaled" "$WIDTH" "$HEIGHT" "$SCALE" 2>&1 <<'PY'
import sys

import yaml

source, target, width, height, scale = sys.argv[1], sys.argv[2], *map(int, sys.argv[3:])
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
c['image_width'], c['image_height'] = width // scale, height // scale
for m, (fx, cx, fy, cy) in ((k, (0, 2, 4, 5)), (p, (0, 2, 5, 6))):
    m[fx] /= scale
    m[fy] /= scale
    m[cx] = (m[cx] + 0.5) / scale - 0.5
    m[cy] = (m[cy] + 0.5) / scale - 0.5
with open(target, 'w') as f:
    yaml.safe_dump(c, f, default_flow_style=None, sort_keys=False)
PY
) || refuse "$problem"

# Succeed when the server answers DESCRIBE of the path with 200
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
    echo "s10-side-camera: rtsp://$RTSP_HOST:$RTSP_PORT/$RTSP_PATH not ready after" \
      "${RTSP_WAIT_SEC} s" >&2
    exit 1
  fi
  sleep 2
done

# shellcheck disable=SC1090
source "$ROS_SETUP"
exec "$GSCAM" --ros-args -r "__ns:=/s10/${side}_camera" -r "__node:=${side}_camera" \
  -r camera/image_raw:=image_raw -r camera/camera_info:=camera_info \
  --params-file "$here/camera/${side}_gscam.yaml" -p "camera_info_url:=file://$scaled"
