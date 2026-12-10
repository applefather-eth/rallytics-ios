#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1
export PIP_DISABLE_PIP_VERSION_CHECK=1 YOLO_AUTOINSTALL=false
export YOLO_CONFIG_DIR="$work/ultralytics"
export PYTHONNOUSERSITE=1
python_bin="$(command -v python3.12 || true)"
if [[ -z "$python_bin" ]]; then
  brew_bin="$(command -v brew || true)"
  if [[ -z "$brew_bin" ]]; then
    for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
      if [[ -x "$candidate" ]]; then brew_bin="$candidate"; break; fi
    done
  fi
  [[ -n "$brew_bin" ]] || { echo 'No Python 3.12 or Homebrew on build image.' >&2; exit 1; }
  prefix="$("$brew_bin" --prefix python@3.12)"
  if [[ ! -x "$prefix/bin/python3.12" ]]; then "$brew_bin" install python@3.12; fi
  python_bin="$prefix/bin/python3.12"
fi
"$python_bin" -m venv "$work/venv"
py="$work/venv/bin/python"
"$py" -m pip install --no-input --retries 2 --timeout 30 \
  'numpy==2.3.5' 'coremltools==9.0' 'ultralytics==8.4.215' \
  'torch==2.15.0' 'torchvision==0.29.2' 'opencv-python==4.11.0.86'
"$py" -m pip check

cd "$work"
curl -fsSL --retry 2 --max-time 90 \
  https://github.com/ultralytics/assets/releases/download/v8.3.0/yolo11x-pose.pt \
  -o yolo11x-pose.pt
echo '013c43543b0751b8918486ba96e01ee44a59040683a07f96cc22bcc2cb7785f8  yolo11x-pose.pt' | shasum -a 256 -c -
"$py" - <<'PY'
import numpy
assert numpy.__version__ == "2.3.5", numpy.__version__
from ultralytics import YOLO
YOLO("yolo11x-pose.pt").export(
    format="coreml", imgsz=(448, 768), half=False, nms=False, device="cpu"
)
PY
test -s yolo11x-pose.mlpackage/Manifest.json
"$py" - <<'PY'
from coremltools.models.utils import load_spec
from coremltools.proto import FeatureTypes_pb2

desc = load_spec("yolo11x-pose.mlpackage").description
assert len(desc.input) == 1, desc.input
image = desc.input[0]
assert image.name == "image" and image.type.HasField("imageType"), image
assert (image.type.imageType.width, image.type.imageType.height) == (768, 448), image
assert len(desc.output) == 1, desc.output
feature = desc.output[0]
assert feature.type.HasField("multiArrayType"), feature
array = feature.type.multiArrayType
shape = tuple(array.shape)
assert len(shape) == 3 and shape[0] == 1 and shape[1] == 56 and shape[2] > 0, feature
assert array.dataType == FeatureTypes_pb2.ArrayFeatureType.FLOAT32, feature
print(f"Verified pose model contract: image 768x448 -> {feature.name} Float32 {shape}")
PY
mkdir -p "$root/models"
test ! -e "$root/models/yolo11x-pose.mlpackage"
cp -R yolo11x-pose.mlpackage "$root/models/"
