"""Opt-in physical iPhone regression for VideoToolbox fallback after bad HEVC data.

Run after building Opal. Installs a test copy and restores the normal build.
Requires macOS FFmpeg with hevc_videotoolbox and a paired development device.
"""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("ios", ROOT / "scripts/ios-device.py")
ios = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ios)


def make_clip(path):
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=3840x2160:r=24",
        "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "22",
        "-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-pix_fmt", "p010le",
        "-b:v", "22M", "-g", "12", "-bf", "0", "-tag:v", "hvc1", "-c:a", "aac", str(path),
    ], check=True)
    packets = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
        "packet=flags,pos,size", "-of", "json", str(path),
    ]))["packets"]
    start = next(i for i in range(120, 144) if "K" in packets[i]["flags"])
    # Damage only coded slice data. Keep MP4 offsets, HEVC headers and the
    # following keyframe intact so a working decoder can resynchronize.
    with path.open("r+b") as video:
        for packet in packets[start:start + 6]:
            pos = int(packet["pos"])
            end = pos + int(packet["size"])
            while pos + 6 <= end:
                video.seek(pos)
                size = int.from_bytes(video.read(4), "big")
                if size < 2 or pos + 4 + size > end:
                    raise ValueError("Expected length-prefixed HEVC")
                kind = (video.read(2)[0] >> 1) & 63
                if kind < 32 and size > 256:
                    video.seek(pos + 4 + 72)
                    video.write(b"\xff" * (size - 72))
                pos += 4 + size


def recovered(log):
    if "OPAL_IOS_SHARED_PLAYER_OK" not in log or "hwdec=no " in log:
        return False
    before, error, after = log.rpartition("hardware accelerator failed to decode picture")
    if not error or "hwdec=videotoolbox-copy" not in before:
        return False
    rates = re.findall(r"vid_frames=\d+ \(([\d.]+)/s\).*?hwdec=videotoolbox-copy", after)
    return len(rates) >= 4 and all(float(rate) >= 23 for rate in rates[-3:])


def run(device, udid):
    with tempfile.TemporaryDirectory(prefix="opal-recovery-") as tmp:
        app = Path(tmp) / "Opal.app"
        subprocess.run(["ditto", ios.OUTPUT, app], check=True)
        make_clip(app / "OpalPreview.mp4")
        normal = ios.OUTPUT
        try:
            ios.OUTPUT = app
            ios.install(device, udid)
            env = {"OPAL_PLAYBACK_STATS": "1", "OPAL_MPV_OPTS": "terminal=yes;msg-level=all=warn,vd=v"}
            command = ["xcrun", "devicectl", "device", "process", "launch", "--device", device,
                       "--terminate-existing", "--console", "-e", json.dumps(env), ios.BUNDLE, "--", "--smoke-test"]
            log = Path(tmp) / "console"
            with log.open("w") as output:
                process = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT)
                try:
                    deadline = time.monotonic() + 25
                    while time.monotonic() < deadline:
                        report = log.read_text(errors="replace")
                        if re.search(r"thermal=(serious|critical)|OPAL_VISIBILITY background", report):
                            raise RuntimeError("Test interrupted by thermal pressure or backgrounding")
                        if recovered(report):
                            return
                        if "hwdec=no " in report or process.poll() is not None:
                            break
                        time.sleep(.5)
                    raise RuntimeError("Did not observe a VideoToolbox error followed by sustained hardware playback")
                finally:
                    ios.stop_physical_app(device)
                    process.terminate()
                    process.wait(timeout=10)
        finally:
            ios.OUTPUT = normal
            ios.install(device, udid)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device")
    run(*ios.physical_device(parser.parse_args().device))
    print("PASS: VideoToolbox recovered and resumed 24 fps playback")
