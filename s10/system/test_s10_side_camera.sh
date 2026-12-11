#!/bin/bash
# Test s10-side-camera.sh with gscam and the ROS setup stubbed and a local stand-in for MediaMTX
# (DESCRIBE of video6: 200, of any other path: 404): it refuses a wrong side and a missing or
# unusable calibration (exit 78), waits for the stream (exit 1), and starts gscam with the
# calibration scaled like the image (512x288).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
listener=''
cleanup() {
  if [ -n "$listener" ]; then kill "$listener" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/run"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

cat >"$work/gscam" <<EOF
#!/bin/bash
printf '%s\n' "\$@" >"$work/gscam.args"
EOF
chmod +x "$work/gscam"
touch "$work/setup.bash"

# A camera_info YAML as the PC calibration tool writes it: size $1, distortion model $2
calibration() {
  cat >"$work/calibration.yaml" <<EOF
image_width: ${1%x*}
image_height: ${1#*x}
camera_name: right_camera
camera_matrix:
  rows: 3
  cols: 3
  data: [401.5, 0.0, 515.25, 0.0, 402.5, 290.75, 0.0, 0.0, 1.0]
distortion_model: $2
distortion_coefficients:
  rows: 1
  cols: 5
  data: [-0.3, 0.1, 0.001, -0.002, -0.01]
rectification_matrix:
  rows: 3
  cols: 3
  data: [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0]
projection_matrix:
  rows: 3
  cols: 4
  data: [300.0, 0.0, 510.0, 0.0, 0.0, 310.0, 288.0, 0.0, 0.0, 0.0, 1.0, 0.0]
EOF
}

# Run the script; expect exit status $1 and, for a refusal, stderr containing $2
run() {
  local status=0
  rm -f "$work/gscam.args"
  GSCAM=${GSCAM:-$work/gscam} ROS_SETUP="$work/setup.bash" CALIBRATION="$work/calibration.yaml" \
    RTSP_HOST=127.0.0.1 RTSP_PORT=${PORT:-1} RTSP_PATH=${RTSP_PATH:-video6} RTSP_WAIT_SEC=0 \
    RUNTIME_DIRECTORY="$work/run" \
    timeout 20 bash "$here/s10-side-camera.sh" "${SIDE-right}" 2>"$work/stderr" || status=$?
  [ "$status" = "$1" ] || fail "exit $status, not $1: $(<"$work/stderr")"
  if [ -n "${2:-}" ]; then
    grep -q -- "$2" "$work/stderr" || fail "stderr without '$2': $(<"$work/stderr")"
  fi
}

calibration 1024x576 plumb_bob
SIDE=front run 78 "usage: s10-side-camera.sh left|right (got 'front')"
SIDE='' run 78 'usage: s10-side-camera.sh left|right'
GSCAM=$work/none run 78 'install ros-jazzy-gscam'
rm "$work/calibration.yaml"
run 78 'no calibration at'
calibration 896x576 plumb_bob
run 78 'is for 896x576, not the 1024x576 stream'
calibration 1024x576 equidistant
run 78 "distortion_model 'equidistant'"
echo 'not: [a camera' >"$work/calibration.yaml"
run 78 'is not a camera_info YAML'
calibration 1024x576 plumb_bob
run 1 'rtsp://127.0.0.1:1/video6 not ready after 0 s' # port 1: nothing listens there
[ ! -e "$work/gscam.args" ] || fail 'gscam started without an RTSP server'

# The stand-in for MediaMTX: it answers each DESCRIBE, 200 for video6 and 404 for other paths
python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
print(s.getsockname()[1], flush=True)
while True:
    c, _ = s.accept()
    request = c.recv(4096).decode()
    found = request.startswith("DESCRIBE rtsp://127.0.0.1:") and "/video6 RTSP/1.0" in request
    c.sendall(b"RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\n" if found else b"RTSP/1.0 404 Not Found\r\n\r\n")
    c.close()
' >"$work/port" &
listener=$!
for _ in $(seq 50); do
  if [ -s "$work/port" ]; then break; fi
  sleep 0.1
done
PORT=$(<"$work/port")
PORT=$PORT RTSP_PATH=video2 run 1 'rtsp://127.0.0.1:[0-9]*/video2 not ready' # 404
[ ! -e "$work/gscam.args" ] || fail 'gscam started on a path that is not there'
PORT=$PORT run 0
expected="--ros-args -r __ns:=/s10/right_camera -r __node:=right_camera"
expected+=" -r camera/image_raw:=image_raw -r camera/camera_info:=camera_info"
expected+=" --params-file $(cd "$here/.." && pwd)/camera/right_gscam.yaml"
expected+=" -p camera_info_url:=file://$work/run/right_camera.yaml"
[ "$(tr '\n' ' ' <"$work/gscam.args")" = "$expected " ] || fail "gscam: $(<"$work/gscam.args")"
python3 - "$work/run/right_camera.yaml" <<'EOF' || fail 'scaled calibration'
import sys

import yaml

with open(sys.argv[1]) as f:
    c = yaml.safe_load(f)
assert (c['image_width'], c['image_height']) == (512, 288), c
assert c['camera_name'] == 'right_camera' and c['distortion_model'] == 'plumb_bob', c
assert c['camera_matrix']['data'] == [200.75, 0.0, 257.375, 0.0, 201.25, 145.125, 0.0, 0.0, 1.0], c
assert c['projection_matrix']['data'][:7] == [150.0, 0.0, 254.75, 0.0, 0.0, 155.0, 143.75], c
assert c['distortion_coefficients']['data'] == [-0.3, 0.1, 0.001, -0.002, -0.01], c
EOF

# The streams and the scale of the script are the ones of the gscam pipelines
script=$here/s10-side-camera.sh
grep -q 'WIDTH=1024 HEIGHT=576 SCALE=2 ' "$script" || fail 'script scale'
for side in left right; do
  pipeline=$here/../camera/${side}_gscam.yaml
  grep -q '! videoscale ! video/x-raw,width=512,height=288 !' "$pipeline" || fail "$side scale"
  grep -q 'image_encoding: rgb8' "$pipeline" || fail "$side encoding"
done
grep -q 'location=rtsp://10.21.33.103:8554/video2 ' "$here/../camera/left_gscam.yaml" ||
  fail 'left stream'
grep -q 'location=rtsp://10.21.33.103:8554/video6 ' "$here/../camera/right_gscam.yaml" ||
  fail 'right stream'
for default in 'left) default_path=video2' 'right) default_path=video6' 'RTSP_HOST:-10.21.33.103}'; do
  grep -qF "$default" "$script" || fail "script default $default"
done
echo 'test_s10_side_camera: ok'
