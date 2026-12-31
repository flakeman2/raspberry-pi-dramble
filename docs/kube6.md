# kube6: the standalone Pi and follow-me R2D2 robot

`kube6` is a Raspberry Pi **4 Model B Rev 1.1** set up on 2026-12-22 at
`192.168.0.66`. It is **not** a k3s cluster node and will not join the cluster:
it is a standalone host for the Coral USB Accelerator and the Freenove 4WD
Smart Car kit. The cluster remains six nodes (`dflake-nettop`, `kube1`–`kube5`);
`kube6` is a seventh Pi-class machine on the same LAN, and unlike the cluster
nodes its only network link is Wi-Fi.

**Project goal:** turn `kube6` into a follow-me robot built on the full Freenove
chassis (4WD motors, pan/tilt servo, ultrasonic, infrared line sensors, light
sensor, RGB LED, buzzer, CSI camera), reproducing and extending
[DeepSpeech recognizes my son speaking, translates back in R2D2 language](https://www.youtube.com/watch?v=Wq58LBXyRFQ)
(2022, Devin Flake): spoken speech in, R2-D2 droidspeak out via
`PyTalk-R2D2`, plus Coral Edge TPU image recognition for person detection and
following. Optionally use the cluster's kagent as a high-level language/agent
layer — including a planned switchable **Jarvis voice** for intelligently
answering questions or directions, in the spirit of `hey-jarvis`; see
[kagent evaluation](#kagent-evaluation).

Status on 2026-12-30: boots cleanly from a 250 GB SATA SSD over a StarTech USB
3.0 cable, with zero storage errors across a 2 GB O_DIRECT soak and two reboots.
The Coral USB TPU is enabled and running EfficientDet-Lite0 inference (~75 ms/frame),
the Freenove repo is fast-forwarded to upstream `a49db4b` with a committed motor
direction patch, the OV5647 CSI camera captures frames through libcamera, and a
new [`flakeman2/kube6-r2d2`](https://github.com/flakeman2/kube6-r2d2) repo holds
the complete local follow-me + TPU + R2-D2 voice stack, verified end-to-end.
Speech input is verified end-to-end and the always-on listener runs live
("hey jarvis" → `faster-whisper` → intent → R2-D2 reply); the chassis bench
test passed with battery cells in — all four motors drive **forward** under
the normal path, steering tracks a person both ways, and the person-lost
failsafe stops the motors. Remaining before floor runs: power isolation —
motor load glitches the camera/Coral through the shared 5 V path, and the
board's own 5 V regulator cannot carry the Pi. See [Roadmap](#roadmap) and
[Pending](#pending).

## Bill of materials

| Component | Detail |
|---|---|
| Board | Raspberry Pi 4 Model B **Rev 1.1** (`c03111`, serial `1000000006c88162`) |
| SoC | Broadcom BCM2711, 4 × Cortex-A72 @ 2000 MHz (`over_voltage=6`) |
| RAM | 4 GB (3.7 GiB visible) |
| Boot disk | 250 GB 2.5" SATA SSD (`/dev/sda`, 232.9 GiB, `sda1` 512 MB vfat `/boot/firmware`, `sda2` ext4 `/`) |
| USB-SATA bridge | **StarTech USB3S2SAT3CB** (`14b0:0206`), `uas` at 5 Gbps, bus-powered |
| Accelerator | Google Coral USB Accelerator (`1a6e:089a` DFU → `18d1:9302` runtime, 896 mA) — Edge TPU enabled via community `libedgetpu` |
| Camera | **OV5647** 5 MP CSI camera (`v4l-subdev0: ov5647 10-0036`, `/dev/video0` `unicam-image`), detected by `camera_auto_detect=1` |
| Audio out | Onboard 3.5 mm `bcm2835_headpho` (card 0) + HDMI; **no capture device** |
| Audio in | **Missing** — needs a USB microphone / USB sound dongle + mic for speech commands |
| Network | Onboard **Wi-Fi** (`wlan0`) at `192.168.0.66/24` via cloud-init netplan; `eth0` has no cable |
| OS | Ubuntu Server 26.04.1 LTS (raspi), kernel `7.0.0-1017-raspi`, Python 3.14.4 |
| k3s | Not installed (standalone by design) |

The stock Ubuntu image was flashed on 2026-12-22 and the install was later
carried over to the SATA SSD; the rootfs usage (3.7 G of 229 G), the tuning
block, and the stale `wtmp` stamp all match the original NVMe install. No SD
card is present — `/boot/firmware` and `/` both live on the USB SSD, as on the
cluster nodes.

**Power caution (observed, not just theoretical):** on 2026-12-31 the Pi took
**three hard resets** (no shutdown sequence in the journal; journald's store
corrupted; one reset truncated a `git pull` in flight and emptied 11 objects
in kube6's `kube6-r2d2` clone — recovered by re-cloning). All three happened
during the speech listener's **model-load disk bursts** (Coral 896 mA +
bus-powered 2.5" SATA SSD + USB mic + full 4-core Whisper load), with a
CanaKit 5.1 V/3.5 A brick and the fleet's 2.0 GHz `over_voltage=6` tuning.
`max_usb_current=1` (above) raised the USB budget 1.2 A → 2 A and one full
60 s live listener run then survived 8 exchanges — but a later offline test
still browned out, so the budget remains marginal. **A powered USB 3 hub for
the SSD (and Coral) is the real fix and is on order.** Mitigations in place
until then: the listener runs as a systemd service so models load once and
stay resident (no repeated cold bursts), and every `git pull` on kube6 is
followed by `sync`.

**With chassis battery power (2026-12-31 evening):** two more findings. In
the parallel configuration (brick + the board's 5 V regulator both feeding the
Pi through USB-C and the 40-pin header), motor load injected transients into
the shared 5 V path — two Coral USB resets in dmesg at the exact moment the
wheels spun, and the camera frame pipe died ~5 s into motor operation
(steering and failsafes kept working). On battery power alone (brick
unplugged — the kit's intended untethered configuration), the kernel logged
**`Undervoltage detected!`** within seconds and the Pi rebooted: the board's
5 V regulator cannot sustain the Pi with the SSD + Coral + mic + Wi-Fi load.
So the untethered robot needs a dedicated 5 V ≥ 3 A buck from the 2S pack to
the Pi's USB-C (and ideally lighter storage than the 2.5" SATA SSD); see
[Pending](#pending) for the full isolation plan.

## Boot tuning

Added to `/boot/firmware/config.txt` under the trailing `[all]` section:

```ini
# host tuning - fleet standard (kube1-kube4), applied 2026-12-22
# radios intentionally left on: wlan0 is this node's only network link
over_voltage=6
arm_freq=2000
gpu_mem=128
# 2026-12-31: total USB-A budget 1.2A -> 2A (CanaKit 5.1V/3.5A PSU). The
# bus-powered SATA SSD + Coral + USB mic browned out the Pi under full CPU load.
max_usb_current=1
```

The fleet's `dtoverlay=disable-wifi` / `disable-bt` lines are deliberately
**omitted**: disabling Wi-Fi would cut off this node's only network link. Backups
on disk: `config.txt.bak.20261222-164207` (pre-tuning),
`config.txt.bak.20261230-193531` (pre-`gpu_mem`), and the pre-`gpu_mem=128`
backup created 2026-12-30.

**`gpu_mem` camera override:** `gpu_mem=16` (fleet default for headless nodes)
selects the cut-down `start4cd.elf` firmware ("variant start_cd"), which has no
VCHIQ camera/ISP services: `bcm2835_mmal_vchiq: Failed to open VCHI service
connection (status=-22)`, no `bcm2835-isp` video nodes, and libcamera reports
zero cameras (rpicam-apps prints its misleading "only supports the Raspberry Pi
platforms" error). Raising to `gpu_mem=128` loads full `start4.elf`, creates the
ISP nodes, and `rpicam-hello --list-cameras` immediately finds the OV5647. The
user approved the GPU memory increase.

Measured on 2026-12-30 with `gpu_mem=16`: `scaling_max_freq=2000000`,
`vcgencmd get_config` reported `arm_freq=2000`, `over_voltage=6`, `gpu_mem=16`,
`get_mem` reported `gpu=16M` / `arm=998M`; under a four-core load `measure_clock
arm` read ~2.00 GHz, `get_throttled=0x0`, SoC 50.6 °C — inside the fleet's
44.8–56.9 °C idle band at 2.0 GHz. The Rev 1.1 board ignores `arm_boost=1`
(1.5 GHz ceiling), but explicit `arm_freq=2000` + `over_voltage=6` works on it.
The OV5647 CSI camera and `dtparam=audio=on` (needed for R2-D2 playback) are
both already enabled.

## Storage history: why the JMicron bridges were replaced

`kube6` started life booting from a 232.9 GB NVMe SSD in a **JMS583** USB 3.1
enclosure. On its first boot the kernel log showed three `uas_eh_abort_handler`
/ `uas_eh_device_reset_handler` storms within the first 100 seconds and two
failed reads on `sda` (`DID_ERROR`, sectors 2184 and 1050888). A reboot to
apply the fleet tuning on 2026-12-22 never came back — the boot disk link, not
the overclock, was the cause.

A replacement **HD203-JMS578-V3.0** SATA-to-USB cable then failed at an
earlier stage: the Pi 4 EEPROM bootloader could not find a boot device on the
USB 3 port. JMS578 is documented as problematic for Pi 4 USB boot (works under
Linux UAS once booted, invisible to the bootloader's BOT-mode enumeration on
USB 3). Both failures were JMicron bridges, in different failure modes.

The **StarTech USB3S2SAT3CB** resolved it. Validation on 2026-12-30, with
`smartmontools` installed:

| Check | Result |
|---|---|
| `lsusb -t` | `Mass Storage, Driver=uas, 5000M`, VID:PID `14b0:0206` |
| 2 GB O_DIRECT write | 2.0 GiB in 7.2 s (**298 MB/s**), md5 verified on readback |
| UAS resets / I/O errors | **0** before and after soak, **0** across two reboots |
| SMART | `PASSED`, 3 power-on hours, 33 °C |

**Lesson:** on Pi 4 boot disks, prefer ASMedia-based adapters (ASM1153E family,
as used by StarTech and The Pi Hut's Pi-tested cable); avoid JMicron bridges
(JMS567/578/583). Reboots are the decisive test — a bridge that boots once can
still fail on the second boot.

## Network and clock

The router assigns `kube6` the static LAN address `192.168.0.66` (confirmed
2026-12-31). `wlan0` has the matching `192.168.0.66/24` with default route
`192.168.0.1`, configured by cloud-init in `/etc/netplan/50-cloud-init.yaml`
(regenerated each boot from the `nocloud` seed). Signal is −45 dBm (quality
65/70), `systemd-networkd` drives the link, `wpa_supplicant` is active. Keeping
the router's static mapping and the host's static netplan address aligned ensures
`.66` is never handed to another client.

The board has no RTC. On boot the clock restores a stale timestamp (the image's
2026-09-16 stamp) and NTP corrects it over Wi-Fi within roughly 3–5 minutes
(`System clock synchronized: yes` by 2026-12-30 19:40 MST). Any TLS-dependent
service started immediately after boot must wait for clock synchronization —
this applies directly to calling kagent over HTTPS (below).

## Prior work to build on

The 2022 video used this project's earlier `flakeman2` repos:

| Repo | Created | Relevance to kube6 |
|---|---|---|
| [`PyTalk-R2D2`](https://github.com/flakeman2/PyTalk-R2D2) | 2021-01-21 | Fork of `hug33k/PyTalk-R2D2`: `r2d2.py` + 31 phoneme WAVs (`a`–`z` plus `c1`, `g1`, `o1`, `s1`, `u1`), 22.05 kHz 16-bit mono. Concatenates clips for an input string, plays via `pyaudio`, writes `out.wav`. The R2-D2 voice for this project. |
| [`DeepSpeech`](https://github.com/flakeman2/DeepSpeech) | 2021-01-16 | Mozilla DeepSpeech fork — the offline STT in the video. Upstream is archived (0.9.3, TensorFlow 1.x / Python 3.6–3.8), so it **cannot** be installed on Ubuntu 26.04 / Python 3.14. Replace with `faster-whisper` (already used in `hey-jarvis`) while keeping the PyTalk-R2D2 output voice. |
| [`DeepPiCar`](https://github.com/flakeman2/DeepPiCar) | 2021-01-13 | SunFounder PiCar-V + TensorFlow + Coral EdgeTPU: `driver/code/{objects_on_road_processor,traffic_objects,deep_pi_car,end_to_end_lane_follower}.py` and `driver/data`. Reference for the earlier Edge TPU detection/drive pipeline, though the car hardware differs. |
| [`Freenove_4WD_Smart_Car_Kit_for_Raspberry_Pi`](https://github.com/flakeman2/Freenove_4WD_Smart_Car_Kit_for_Raspberry_Pi) | 2020-12-28 | 4 commits on 2021 base: headless CLI plus `input_navigation.py` (evdev). Superseded by upstream and **archived 2026-12-31**; kept read-only for the 2022 video's history. |

## Freenove 4WD Smart Car repository

Local clone: `/home/pi/github.com/Freenove_4WD_Smart_Car_Kit_for_Raspberry_Pi`
(user `pi` on `kube6`). Comparison as of 2026-12-30:

| | State | Relation |
|---|---|---|
| kube6 clone | `a49db4b` + local `2ad3cc1`, `master` | Fast-forwarded from `faa05be` (113 files), `origin` switched to HTTPS. One committed 4-line edit negating all four duty values in `Code/Server/motor.py` `Ordinary_Car.set_motor_model()`; saved at `/home/pi/motor-direction.patch` |
| flakeman2 fork | `a95286b` (2021-01-14), `master` | 4 commits ahead of its 2021-01-07 merge base `7b0e228`; **143 commits / 264 files behind** current upstream. Changes: `Code/Server/.gitignore`, new `input_navigation.py` (176 lines, evdev keyboard/controller navigation), and small fixes in `main.py`, `server.py`, `test.py` (+237/−36 lines total) |
| upstream | `a49db4b` (2026-03-12), `master` | Full 2025 rewrite of `Code/Server`: lowercase module names (`motor.py`, `buzzer.py`, `pca9685.py`, …), new `car.py`, `message.py`, `parameter.py`, `tcp_server.py`, multiprocessing queues, `picamera2`-based `camera.py`; +2492/−1188 lines in `Code/Server` since kube6's checkout |

**Decision executed: fast-forwarded the kube6 clone to upstream; did not merge
or cherry-pick the 2021 fork.**

1. Saved the 4-line duty negation, reverted `Code/Server/Motor.py`, removed
   `__pycache__`, then `git pull --ff-only` cleanly to `a49db4b` (no 1.1 GB
   re-clone over Wi-Fi).
2. Ported the four negations into upstream's `Code/Server/motor.py`
   `Ordinary_Car.set_motor_model()` and committed locally as `2ad3cc1` "Invert
   Freenove motor duty signs for kube6 chassis wiring"; saved diff at
   `/home/pi/motor-direction.patch`.
3. flakeman2's main feature is **upstream-native**: `Code/Server/main.py` has
   `-t/--terminal` and `-n/--no-gui`. `-n` still constructs `QApplication`, so
   `python3-pyqt5` is installed and `QT_QPA_PLATFORM=offscreen` is required.
   First run creates `params.json` (`Connect_Version=2`, `Pcb_Version=1`,
   `Pi_Version=1` on kube6). Python 3.14 switched Linux's default
   multiprocessing method to `forkserver`, which cannot pickle the PyQt window
   when `main.py` spawns its LED/camera processes — `kube6-r2d2` imports the
   Freenove modules directly (`motor.py`, `ultrasonic.py`, `infrared.py`) and
   bypasses `main.py`. The only fork-only functionality left is
   `input_navigation.py` (not ported; not needed).
4. Avoid `Code/setup.py`: interactive, rewrites `/boot/firmware/config.txt`, and
   calls `sudo pip3` (blocked by PEP 668). Dependencies were installed via apt
   and a Python 3.11 `uv` venv; see the complete audited list in
   [`kube6-r2d2/docs/system-packages.md`](https://github.com/flakeman2/kube6-r2d2/blob/main/docs/system-packages.md).
5. The 2021 `flakeman2/Freenove_4WD_Smart_Car_Kit_for_Raspberry_Pi` fork was
   **archived on 2026-12-31**: its headless CLI is upstream-native, and its
   only remaining unique file (`input_navigation.py`) imports deleted module
   names. `kube6-r2d2` is now the project's code home; keep the fork read-only
   for the 2022 video's history and port `input_navigation.py` there only if
   keyboard/controller control is ever wanted.

## Follow-me robot architecture

Implemented in [`flakeman2/kube6-r2d2`](https://github.com/flakeman2/kube6-r2d2)
(cloned on kube6 at `/home/pi/github.com/kube6-r2d2`). Full dependency matrix:
[`docs/dependencies.md`](https://github.com/flakeman2/kube6-r2d2/blob/main/docs/dependencies.md)
and [`docs/system-packages.md`](https://github.com/flakeman2/kube6-r2d2/blob/main/docs/system-packages.md)
in that repo.

All **real-time** work stays local on `kube6`; the cluster is optional and only
for slow, high-level language/agent tasks.

```
  OV5647 CSI ──▶ OpenCV/preprocess ──▶ Coral Edge TPU (INT8 TFLite)
                                         │ person bbox + confidence
  Ultrasonic + IR ── safety interlock ──▶ follow controller (PD steering, speed)
                                         │ set_motor_model()
                                         ▼
                                  Freenove 4WD chassis
  USB mic ──▶ wake word + faster-whisper ──▶ intent ──▶ [kagent A2A, optional]
                                                  └──▶ PyTalk-R2D2 ──▶ 3.5 mm speaker
                                                       (R2-D2 bleeps/speech)
```

### Implemented local stack (verified 2026-12-30)

| Module | What runs on kube6 | Verified result |
|---|---|---|
| `kube6_r2d2/camera.py` | `rpicam-vid --codec yuv420` → 320×320 raw I420 on stdout → numpy BT.601 I420→RGB in the Python 3.11 venv (Ubuntu's rpicam-apps 1.11.1 has no `--format rgb888`) | 320×320 RGB888 frames at ~15 fps; `picamera2` capture also passes |
| `scripts/coral-check.c` / `scripts/tpu_detect.py` | Community `libedgetpu1-std` (`16.0TF2.19.1-1`), `libusb-1.0-0` USB transport; EfficientDet-Lite0 320 PTQ Edge TPU + COCO labels | 1 USB delegate OK (`1a6e:089a` → `18d1:9302`); `parrot.jpg` → `bird 0.88` in 95 ms |
| `kube6_r2d2/detector.py` + `follow.py` | 320×320 person detection + proportional steering loop | ~75 ms TPU/frame live from CSI (~7 fps end-to-end) |
| `kube6_r2d2/controller.py` | Freenove `Ordinary_Car` (`smbus2` via `compat/smbus.py`), `Ultrasonic`, `Infrared`; `LGPIOFactory` for gpiozero on `/dev/gpiochip0`; hard ultrasonic stop interlock | PCA9685/HC-SR04/IR initialize; interlock holds motors at 0 duty while HC-SR04 reads ~1.9 cm |
| `r2d2_say.py` | Ported `PyTalk-R2D2` (31 phoneme WAVs, 22050 Hz 16-bit mono), `aplay` ALSA primary backend | R2-D2 WAV rendered via `aplay` |

**Python split:** `tflite-runtime==2.14.0` (last aarch64 wheel) requires Python
3.11 and `numpy==1.26.4`; Ubuntu's `picamera2`/`pyqt5`/`gpiozero` apt packages
target system Python 3.14. A `uv`-managed venv at `/home/pi/robot-venv`
(Python 3.11.18) runs the robot/TPU code and reads camera frames over a pipe,
avoiding any cross-interpreter driver bridge.

### Vision and following (Coral Edge TPU)

- The Coral only executes **INT8-quantized, Edge-TPU-compiled TFLite CNNs**
  (see [kagent.md](kagent.md#layout)); use a Coral model-zoo detector such as
  `efficientdet-lite0` or `mobilenet-ssd` with the COCO `person` class, at
  300×300–320×320 input. `libedgetpu1-std` first, `-max` only if thermals and
  USB power prove stable. Expect ~10–15 FPS with OpenCV preprocessing on the
  Pi's CPU; run detection in a separate process/thread from motor control.
- Control law: target = horizontal offset of the largest/highest-confidence
  person bbox from frame center; steering = P/D on that offset with a deadband
  and speed cap; distance/area sets forward speed or a stop threshold.
- Safety interlocks from the chassis itself: `Ultrasonic.get_distance()` is a
  hard stop below `stop_distance_cm` (28 cm) or on missing echo, `infrared` line
  sensors can halt at a table edge, and `chassis.stop()` runs in a `finally`
  block on process exit or target-loss timeout. Never let an inference stall
  leave the motors powered.
- Optional target lock so it follows *the user* rather than any passerby: face
  detection/re-ID or a simple appearance embedding on CPU, combined with the
  person detector. Keep it opt-in and fail-safe.

### Speech: PyTalk-R2D2 out, modern STT in

- **Output (done):** `PyTalk-R2D2` was ported into `kube6-r2d2/r2d2_say.py`
  (31 WAVs: `a`–`z` plus `c1`, `g1`, `o1`, `s1`, `u1`; 22050 Hz 16-bit mono)
  with `aplay` as the primary ALSA backend — PortAudio/`sounddevice` raises
  `PaErrorCode -9999` on headless Ubuntu without PulseAudio, so it is optional
  (`--backend sounddevice`). `follow.py` already chirps on person acquire/lost
  events; mapping recognized text to R2-D2 speech is the next step.
- **Input (working, verified 2026-12-31):** the original 3.5 mm analog mic was
  broken (power-only USB connector, never enumerated; Pi 4's 3.5 mm jack is
  output-only). Replaced with the [DUNGZDUZ Mini USB
  Microphone](https://www.amazon.com/dp/B0CNVZ27YH) (ASIN `B0CNVZ27YH`, ~$9.99),
  which enumerates as card 3 `USB PnP Sound Device` (TI **PCM2902** codec,
  `08bb:2902`, plugged into a Pi USB-A port). Verified end-to-end on the robot:
  - Capture: `arecord -D plughw:3,0 -f S16_LE -r 16000 -c 1`, `Mic` control at
    **50 %** gain. Speech from a few feet away lands at ~−12 to −26 dBFS bursts
    over a ~−44 dBFS floor, zero clipped samples (peak −0.7 dBFS — 50 % is the
    ceiling; drop toward 40 % if loud speech ever clips). The noise floor shows
    energy around ~200 Hz and **no 1 kHz USB whine** despite the Coral TPU and
    SATA SSD sharing the bus. The chip also exposes an `Auto Gain Control`
    mixer control (left on; revisit if the floor pumps).
  - Wake word: `openwakeword` `hey_jarvis` scores **0.995** on a spoken
    "Hey Jarvis" and **0.001** on the passive noise-floor clip — clean
    detection, no false positives. Packaging note: the 0.6.0 wheel ships **no
    models**; run `openwakeword.utils.download_models(model_names=["hey_jarvis_v0.1"])`
    (GitHub release assets, ~6 s) and construct
    `Model(wakeword_models=["hey_jarvis"], inference_framework="onnx")` — the
    default `Model()` tries missing `.tflite` files because `tflite-runtime`
    (needed for the Coral detector) is importable, and
    `openwakeword`'s `.tflite` assets are not in the wheel.
  - STT: `faster-whisper` `base.en` int8 (CPU) transcribes a 6 s / 16 kHz clip
    in **5.4 s** with the phrase recognized correctly. Model loads in ~16 s
    (first run downloads from Hugging Face). Plan to pass `vad_filter=True` in
    the listener to skip the silent stretches and cut latency.
  - `requirements-speech.txt` is now installed in `/home/pi/robot-venv`
    (`faster-whisper==1.2.1`, `openwakeword==0.6.0`, pulling `ctranslate2`,
    `onnxruntime`, `scipy`, `tokenizers` — all with aarch64 wheels; `numpy`
    stays 1.26.4).
- Python packages live in `/home/pi/robot-venv` (`uv`, Python 3.11.18) for the
  robot/TPU code and system apt packages for camera/GPIO/ALSA; do not rely on
  `Code/setup.py`'s `sudo pip3`.

### kagent evaluation

**What is available** ([kagent.md](kagent.md)): kagent `1.0.1` + Agent Substrate
`1.0.0` on the k3s cluster, with `coach` as the only agent today. The controller
Service is ClusterIP-only; its UI nginx publishes `/api`, `/a2a` and `/mcp` at
`kagent.devinflake.com` / `kagent.flakeman2.com` behind Traefik `lan-vpn-only`
plus `basic-auth`. The model is cloud `glm-5.3` via OpenCode's OpenAI-compatible
endpoint, keyed from the `kagent-model` SealedSecret; sessions live in Postgres
and Agent actors run in gVisor sandboxes.

**Where kagent fits (yes, with a clear boundary):**

1. **High-level intent and conversation.** Free-form or multi-turn commands
   ("come find me", "patrol the living room", "what do you see?", "say hello to
   <name>") are a natural fit for a new `kube6-robot` AgentTemplate/Agent with
   its own long-lived session — much closer to the R2-D2 personality in the video
   than a keyword table. It can also log notable events or send Telegram
   notifications through the existing coach pattern.
2. **Robot-as-MCP-server.** Run a small LAN-only MCP HTTP server on `kube6`
   with a narrow allow-list (`get_status`, `get_tpu_detections`, `set_mode`,
   `speak_r2d2`, `get_obstacles`), register it as a `RemoteMCPServer` in
   `cluster/kagent/` (GitOps, the same pattern as `coach-tools`), and let the
   agent call it. This keeps motors behind explicit, auditable commands.
3. **Robot-as-A2A-client.** `kube6` can call the A2A 1.0 endpoint through the
   Traefik-gated `/a2a` route (`SendMessage`, `ROLE_USER`, flat parts) with the
   shared basic-auth credential, e.g. when local intent matching is uncertain.
   Wait for NTP sync before any HTTPS call (see [Network and clock](#network-and-clock)).
   Keep the robot's MCP server LAN-only and token/mTLS protected; never widen
   the kagent controller's ClusterIP Service or add an unauthenticated IngressRoute.

**Where kagent does not fit (do locally on kube6):**

- **Real-time follow control** — Wi-Fi → Traefik → cloud LLM round-trips are
  hundreds of milliseconds to seconds and unacceptable in a motor control loop.
- **Edge TPU inference** — [kagent.md](kagent.md#layout) already records that
  nothing in kagent uses Coral and it has no Coral provider. Detection belongs
  in the local Python process talking to `libedgetpu`.
- **Wake word, STT, and PyTalk-R2D2 playback** — low-latency, offline-capable,
  and must keep working when the cluster or WAN is down. The robot's local
  controller should work fully standalone, with kagent as an optional upgrade.

### Planned: R2-D2 ↔ Jarvis voice switch (design only, saved for 2026-01-01)

**Idea:** keep R2-D2 as the default personality (the 2022 video), but add a
switchable **Jarvis persona** for intelligent spoken answers and directions,
in the spirit of [`hey-jarvis`](https://github.com/flakeman2/hey-jarvis) but
driving the robot through kagent. Switch via `--voice r2d2|jarvis`, a local
voice command ("switch to Jarvis" / "switch back to R2-D2"), or an MCP
`set_voice` call. Neither mode requires cloud STT or cloud TTS.

| Layer | R2-D2 mode (default) | Jarvis mode (planned) |
|---|---|---|
| Wake / STT | shared local pipeline: USB mic → `openWakeWord` ("hey r2d2" / "hey jarvis") → VAD → `faster-whisper` `base.en`/`small.en` int8 in `/home/pi/robot-venv` | same |
| Intent | local keyword/intent table (`come here`, `stop`, `follow`, `status`, `switch to jarvis`) | kagent `kube6-robot` Agent over LAN-only A2A/MCP, parsed into the same validated intent allow-list |
| Speech out | `r2d2_say.py` (31 PyTalk-R2D2 phoneme WAVs, `aplay` ALSA card 0) | Piper TTS (`piper-tts==1.9.2` has an aarch64 wheel; `en_US-lessac-low.onnx`, 63 MB, 16 kHz) → WAV → `aplay` ALSA card 0; short 1–3 sentence replies |
| Behavior status | R2-D2 chirps on acquire/lost/obstacle | spoken status ("Following you", "Obstacle ahead", "Stopping") |

**LAN-only kagent wiring:**

1. `kube6` hosts a small **MCP HTTP server bound to `wlan0` only**
   (`192.168.0.66`, bearer-token protected, token in a `0600` file on kube6).
   Tools are narrow and auditable: `get_status`, `get_detections`,
   `get_obstacles`, `set_mode {follow|stop|patrol}`, `set_voice {r2d2|jarvis}`,
   `speak`. **No raw motor-power tool** — the LLM can request a mode, never
   close the motor control loop.
2. Register that endpoint as a `RemoteMCPServer` in `cluster/kagent/` GitOps
   (same pattern as `coach-tools`) and add a `kube6-robot` AgentTemplate +
   Agent with its own long-lived Postgres session and a system prompt covering
   persona, brevity, voice selection, and the robot's safety rules. Reuse the
   existing `kagent-model` ModelConfig (`glm-5.3` via OpenCode Go); no new
   model, secret, or ingress.
3. For kube6 → agent calls, use the Traefik-gated A2A 1.0 `/a2a` route
   (`kagent.devinflake.com`, `lan-vpn-only` + `basic-auth`) and wait for NTP
   sync before any HTTPS request (see [Network and clock](#network-and-clock)).
   kagent stays reachable only on LAN/VPN; never widen the controller's
   ClusterIP Service or add an unauthenticated IngressRoute.

**Safety and failure modes:** the real-time follow loop, Edge TPU detection,
wake word, STT, and both TTS backends stay local on kube6. A local policy layer
validates every agent-proposed intent against the allow-list and enforces the
HC-SR04 hard stop, IR line halt, motor failsafe, and command timeouts. Give an
immediate local chirp on wake so the pause feels intentional (expected latency
~1–3 s STT + ~1–3 s kagent + ~0.5–1 s Piper). If the cluster, WAN, or NTP is
unavailable, Jarvis mode falls back to the local intent table and R2-D2 voice —
the robot stays fully standalone.

**Hardware prerequisite:** a working USB mic (see above) plus a 3.5 mm speaker
for ALSA playback.

## Roadmap

| Phase | Work | Status |
|---|---|---|
| 0. Foundation | Fast-forward Freenove repo, commit motor-direction patch, install apt + Python 3.11 venv deps, verify CSI capture and chassis I/O | **Done** (`gpu_mem=128` required for camera) |
| 1. Coral | Community `libedgetpu1-std`, `libusb` USB delegate, `gasket-dkms` (PCIe only), TPU detection test | **Done** (`bird 0.88` @ 95 ms) |
| 2. Follow-me | EfficientDet-Lite0 person detector + proportional steering loop with HC-SR04 hard stop and motor failsafe | **Bench-verified 2026-12-31 with cells in (rail 8.04 V, 7.95–8.01 V under 4-motor load)**: all four motors alive (two intermittent motor plugs reseated), positive duty spins all four wheels **forward** (patch `2ad3cc1` verified), live follow loop steers correctly both directions toward an off-center person, person-lost failsafe stops the motors, R2-D2 beeps on acquire/lost. Remaining before floor runs: power isolation (below) — under motor load the camera pipe died and the Coral logged USB resets |
| 3. Voice | Port PyTalk-R2D2 to ALSA; add USB mic; `openWakeWord` + `faster-whisper` STT; speech → R2-D2 reply | **Done through the listener**: `kube6_r2d2/listener.py` verified **live** on 2026-12-31 — 8 wake exchanges in 60 s (`hey_jarvis` scores 0.61–0.999), Whisper transcribed free-form speech, intents matched, R2-D2 chirps replied; reader-thread build passes the offline regression. Wake word stays `hey_jarvis` (custom `hey R2D2` training recipe parked in `kube6-r2d2/training/wakeword/`). Remaining: R2-D2 ↔ Jarvis persona switch (Piper) |
| 4. Personalize | Optional target re-ID and personality/behaviors; systemd unit (`systemd/kube6-follow-me.service` drafted) + watchdog + log rotation | Not started |
| 5. kagent | LAN-only MCP bridge on kube6 + `kube6-robot` Agent in `cluster/kagent/`; optional A2A fallback | **Design saved above** (R2-D2 ↔ Jarvis voice switch); implementation 2026-01-01 |

## Pending

- **Power isolation before floor runs (top bench priority):** with cells in
  (2 × 18650 charged to 4.15 V; rail 8.04 V idle, 7.95–8.01 V under four-motor
  load — the pack is healthy), three supply configurations were measured on
  2026-12-31:
  1. **USB-C brick alone** (CanaKit 5.1 V / 3.5 A): marginal — three brownouts
     during disk-burst peaks.
  2. **Brick + board 5 V in parallel** (the default once the chassis switch is
     on): mostly stable, but under motor load the shared 5 V path carried
     transients into the Pi — dmesg logged two Coral SuperSpeed resets at the
     exact moment the wheels spun, and the `rpicam-vid` frame pipe died ~5 s
     into motor operation (no kernel CSI errors; the steering/failsafe logic
     kept working and the run ended cleanly).
  3. **Board regulator alone** (brick unplugged — the kit's intended
     untethered configuration): **hard undervoltage** — kernel
     `Undervoltage detected!` within seconds and a reboot. The board's 5 V
     regulator cannot sustain the Pi with the SATA SSD + Coral + mic + Wi-Fi.

  Next steps, in order: insulate the **5 V pins (2 and 4)** on the Pi's 40-pin
  header so the board cannot backfeed the Pi (bench Pi stays on the brick,
  board runs motors/sensors from the battery — one supply each), then rerun
  the follow loop and confirm the camera and Coral survive motor load. Order
  the **powered USB 3 hub** for the SSD/Coral (bench). For **untethered**
  operation the Pi needs its own solid source: a 5 V ≥ 3 A buck converter from
  the 2S pack to the Pi's USB-C (bypassing the board's weak regulator), and
  seriously consider dropping the bus-powered 2.5" SATA SSD (~1 A) for an SD
  or USB-stick boot on the robot profile. Optionally add 0.1 µF ceramics
  across each motor's terminals for brush noise.
- **Physical chassis check (bench-verified 2026-12-31):** cells installed,
  rail verified, and with the chassis elevated: all four motors alive after
  reseating two intermittent motor plugs (right-rear, then left-rear — same
  loose-plug class); the 4-motor sweep and combined pulses run clean; positive
  duty spins all four wheels **forward** (motor patch `2ad3cc1` verified);
  the live follow loop (`follow -v --stop-distance-cm 0`) steered correctly
  toward an off-center person in both directions, stopped the motors on
  person-lost (grace → lost → 0 duty), and beeped R2-D2 on acquire/lost.
  HC-SR04 now reads real distances (~1.2 m with a person in front — the
  earlier ~1.9 cm bench reading was an artifact of the unpowered board).
  Before floor runs: restore the default 28 cm interlock, and re-verify
  HC-SR04 mounting with the robot upright.
- **Speech listener (done 2026-12-31):** `kube6_r2d2/listener.py` ties the
  verified pieces together and ran live: `hey jarvis` wake → energy-gated
  utterance capture → `faster-whisper` (`base.en` int8, `vad_filter`) → local
  intent table (`follow`, `stop`, `status`, voice-switch stubs) → R2-D2 reply
  via `r2d2_say`. A daemon reader thread keeps frames flowing during
  transcription (the first build dropped audio mid-exchange), the backlog is
  flushed after each reply so the robot's own chirps can't re-trigger it, and
  the capture card is auto-detected at startup (`--device auto`) because the
  mic's ALSA card number shifts between boots (3 → 1 after a reboot). Mic gain
  is 50 %, persisted with `sudo alsactl store` (it reset to 0 % after a
  reboot). `HF_HUB_OFFLINE=1` keeps model loads off the network. A
  `systemd/kube6-listener.service` unit is in the repo but left **disabled**
  until the power situation is fixed — enable with
  `sudo cp systemd/kube6-listener.service /etc/systemd/system/ && sudo systemctl enable --now kube6-listener`.
  Remaining voice work: the R2-D2 ↔ Jarvis persona switch (Piper TTS) and the
  LAN-only kagent MCP/A2A bridge per the plan above.
- **Powered USB 3 hub (order it):** the brownout saga above shows
  `max_usb_current=1` was necessary but not sufficient; get the SSD (and
  Coral) off the Pi's 5 V rail. Until it arrives, avoid repeated
  model-load/cold-cache bursts on kube6 and `sync` after every `git pull`.
- **Motor patch stays local:** `2ad3cc1` lives only in kube6's clone of
  upstream (saved at `/home/pi/motor-direction.patch`); it is deliberately not
  pushed to upstream or to the archived `flakeman2` fork.
- **Optional hardening:** mask `ModemManager` (no WWAN hardware, as done on the
  cluster nodes), and consider a small RTC or NTP-gated startup for services
  needing an accurate clock right after boot.
- **Docs cross-reference:** `README.md` and [hardware.md](hardware.md) still
  describe only the six cluster nodes; `kube6` is deliberately outside the
  cluster, so this page is the record for it.
