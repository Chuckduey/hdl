# Running PetaLinux 2022.2 in Docker (Ubuntu 20.04 container on an Ubuntu 24.04 host)

PetaLinux 2022.2 officially supports Ubuntu 18.04/20.04, not 24.04. These steps
build a small Ubuntu 20.04 **Docker container** to run PetaLinux on your 24.04
machine. Vivado and Vitis stay on the host as they are. The container only runs
the PetaLinux tools, and it can see your home directory, so it can read your
`.xsa` hardware exports.

---

## 0. A few Docker terms first

| Term | What it means here |
|------|--------------------|
| **Image** | A read-only template, like a "frozen" Ubuntu 20.04 install with all PetaLinux dependencies. You build it once from a recipe file called a `Dockerfile`. |
| **Container** | A running instance of an image. You get a shell inside it, like SSH-ing into a tiny Ubuntu 20.04 box. |
| **Bind mount** (`-v host_path:container_path`) | Makes a host folder show up inside the container. Files are **shared live**. Nothing is copied. |
| `--rm` | Deletes the container when you exit. That's fine because **all your real data lives in bind-mounted folders** on the host. |

The plan:

```
Ubuntu 24.04 host
├── /home/<you>                  ← Vivado/Vitis projects (mounted into container at the same path)
└── /data   (new SATA drive)
    ├── docker/                  ← Docker's own storage (images, container layers)
    ├── xilinx/
    │   ├── installers/          ← petalinux-v2022.2-*-installer.run, BSPs
    │   ├── petalinux/2022.2/    ← PetaLinux tools get installed here (once)
    │   └── docker/petalinux-2022.2/  ← Dockerfile + entrypoint.sh
    └── projects/                ← PetaLinux projects (builds are 30–100 GB each!)
```

**Main rule:** the container sees `/home/<you>` and `/data` at the **same
paths** as the host. A path that works on the host works in the container too
(for example, `--get-hw-description=/home/<you>/vivado/proj/design_1_wrapper.xsa`).

PetaLinux itself is installed **onto `/data`, not into the image**. The image
stays small (about 2–3 GB) and holds only the Ubuntu 20.04 packages. You can
rebuild the image without reinstalling PetaLinux.

---

## 1. Prepare the new SATA drive and mount it at `/data`

You said you're comfortable adding drives, so here are just the specifics:

- **Mount point:** `/data`. It's short and permanent. (`/mnt` is meant for
  temporary mounts and `/media` is for removable automounts.)
- **Filesystem:** `ext4`. Do **not** use NTFS or exFAT. PetaLinux/Yocto needs
  Linux permissions, symlinks, and case-sensitive file names.
- **Size:** 500 GB or more is comfortable (PetaLinux tools ~15 GB, plus
  30–100 GB per project build, plus Docker images).

```bash
# Example only. Use YOUR device name (check with: lsblk)
sudo mkfs.ext4 -L data /dev/sdX1
sudo mkdir -p /data
sudo blkid /dev/sdX1          # copy the UUID
```

Add to `/etc/fstab`:

```
UUID=<your-uuid>  /data  ext4  defaults,noatime  0  2
```

```bash
sudo systemctl daemon-reload
sudo mount -a
df -h /data                   # confirm it's mounted
```

Create the folder layout and make it yours (PetaLinux **refuses to install or
run as root**, so your normal user must own these folders):

```bash
sudo mkdir -p /data/docker
sudo mkdir -p /data/xilinx/installers /data/xilinx/petalinux/2022.2 \
              /data/xilinx/docker/petalinux-2022.2 /data/projects
sudo chown -R $USER:$USER /data/xilinx /data/projects
```

Copy the Xilinx files you downloaded into `/data/xilinx/installers/`, for
example:

```bash
cp ~/Downloads/petalinux-v2022.2-*-installer.run /data/xilinx/installers/
cp ~/Downloads/*.bsp /data/xilinx/installers/      # if you have any BSPs
chmod +x /data/xilinx/installers/petalinux-v2022.2-*-installer.run
```

> Tip: compare the installer's `md5sum` against the checksum on the Xilinx
> download page. A truncated download is a common cause of install failures.

---

## 2. Install Docker on Ubuntu 24.04 (storage on `/data`)

### 2a. Tell Docker to store everything on `/data` *before* installing it

When the Docker package installs, it starts the daemon right away and reads
`/etc/docker/daemon.json`. If you create that file first, nothing ever gets
written to your nearly full system drive.

```bash
sudo mkdir -p /etc/docker
sudo tee /etc/docker/daemon.json > /dev/null <<'EOF'
{
  "data-root": "/data/docker",
  "features": { "containerd-snapshotter": false }
}
EOF
```

- `data-root` sets where Docker keeps images and containers.
- `containerd-snapshotter: false` keeps the classic `overlay2` storage, which
  stays inside `data-root`. Newer Docker versions otherwise default to storing
  images under `/var/lib/containerd` on the **system** drive.

### 2b. Remove any old or snap versions of Docker

```bash
sudo snap remove docker 2>/dev/null
for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
  sudo apt-get remove -y $pkg 2>/dev/null
done
```

### 2c. Install Docker Engine from Docker's official repository

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
```

### 2d. Make Docker wait for the `/data` drive at boot

If Docker starts before `/data` is mounted, it silently creates an empty
`/data/docker` on your system drive. This override prevents that:

```bash
sudo mkdir -p /etc/systemd/system/docker.service.d
sudo tee /etc/systemd/system/docker.service.d/override.conf > /dev/null <<'EOF'
[Unit]
RequiresMountsFor=/data
EOF
sudo systemctl daemon-reload
sudo systemctl restart docker
```

### 2e. Let your user run Docker without `sudo`

```bash
sudo usermod -aG docker $USER
```

**Log out and log back in** (or reboot) for this to take effect. Then verify:

```bash
docker run --rm hello-world
docker info | grep -E "Docker Root Dir|Storage Driver"
#  Storage Driver: overlay2
#  Docker Root Dir: /data/docker      <-- must say /data/docker
```

> Note: being in the `docker` group is effectively root access on this
> machine. That's normal for a personal workstation.

---

## 3. Create the Docker image recipe

All of the following files go in `/data/xilinx/docker/petalinux-2022.2/`.

```bash
cd /data/xilinx/docker/petalinux-2022.2
```

### 3a. `Dockerfile`

Create it with `nano Dockerfile` (or any editor) and paste:

```dockerfile
# PetaLinux 2022.2 build environment
FROM ubuntu:20.04

# These are filled in at build time so the container user matches YOUR host user
ARG USER_NAME=petalinux
ARG USER_UID=1000
ARG USER_GID=1000

ENV DEBIAN_FRONTEND=noninteractive

# --- PetaLinux 2022.2 host dependencies (UG1144 + plnx-env-setup list) ---
RUN dpkg --add-architecture i386 && \
    apt-get update && \
    apt-get install -y \
      iproute2 gawk python3 python2 build-essential gcc git make net-tools \
      libncurses5-dev libncurses5 libtinfo5 zlib1g-dev zlib1g:i386 libssl-dev \
      flex bison libselinux1 gnupg wget curl ca-certificates git-core diffstat \
      chrpath socat xterm autoconf libtool tar unzip texinfo gcc-multilib \
      automake screen tmux pax gzip cpio xz-utils debianutils iputils-ping \
      python3-pip python3-pexpect python3-git python3-jinja2 pylint \
      libegl1-mesa libsdl1.2-dev locales lsb-release bc rsync file kmod \
      expect sudo vim nano less tzdata xvfb x11-utils && \
    rm -rf /var/lib/apt/lists/*

# --- Yocto needs a UTF-8 locale ---
RUN locale-gen en_US.UTF-8 && update-locale LANG=en_US.UTF-8
ENV LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8

# --- PetaLinux requires /bin/sh to be bash, not dash ---
RUN echo "dash dash/sh boolean false" | debconf-set-selections && \
    dpkg-reconfigure -f noninteractive dash

# --- Create a user with the SAME name/UID/GID as you on the host ---
#     (so files written into your home directory are owned by you, not root)
RUN (getent group ${USER_GID} > /dev/null || groupadd -g ${USER_GID} ${USER_NAME}) && \
    useradd -M -u ${USER_UID} -g ${USER_GID} -s /bin/bash -d /home/${USER_NAME} ${USER_NAME} && \
    echo "${USER_NAME} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/${USER_NAME} && \
    chmod 0440 /etc/sudoers.d/${USER_NAME}

# --- Entrypoint sources PetaLinux settings.sh automatically ---
ENV PLNX_SETTINGS=/data/xilinx/petalinux/2022.2/settings.sh
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

# Shows "(petalinux-2022.2)" in front of your prompt (Ubuntu's default .bashrc uses this)
ENV debian_chroot=petalinux-2022.2

USER ${USER_NAME}
WORKDIR /home/${USER_NAME}
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["/bin/bash"]
```

### 3b. `entrypoint.sh`

This runs every time the container starts. It loads the PetaLinux environment
and then runs your shell or command.

```bash
#!/bin/bash
# Load PetaLinux tools (if installed), then run the requested command.
PLNX_DIR="$(dirname "$PLNX_SETTINGS")"
if [ -f "$PLNX_SETTINGS" ]; then
    # IMPORTANT: pass the install folder as an argument.
    # settings.sh treats its first argument as the install folder. If you
    # source it with no arguments, it sees THIS script's arguments instead
    # (e.g. "/bin/bash") and sets PETALINUX=/usr/bin/bash.
    source "$PLNX_SETTINGS" "$PLNX_DIR"
else
    echo "NOTE: PetaLinux not installed yet (expected $PLNX_SETTINGS)."
fi
exec "$@"
```

> **Important:** `entrypoint.sh` is **copied into the image** when you run
> `docker build`. If you edit this file (or the `Dockerfile`) later, the change
> does nothing until you rebuild the image with the command in step 3c.

### 3c. Build the image

```bash
cd /data/xilinx/docker/petalinux-2022.2
docker build \
  --build-arg USER_NAME=$(id -un) \
  --build-arg USER_UID=$(id -u) \
  --build-arg USER_GID=$(id -g) \
  -t petalinux:2022.2 .
```

This takes a few minutes the first time (it downloads Ubuntu 20.04 and
installs about 1 GB of packages). When it finishes:

```bash
docker images
# REPOSITORY   TAG      IMAGE ID       CREATED          SIZE
# petalinux    2022.2   ...            ...              ~2.5GB
```

---

## 4. Create a launcher script, so you never have to type `docker run`

Create `~/bin/petalinux-2022.2`:

```bash
mkdir -p ~/bin
nano ~/bin/petalinux-2022.2
```

Paste:

```bash
#!/usr/bin/env bash
# Start the PetaLinux 2022.2 container (Ubuntu 20.04).
#   petalinux-2022.2                  -> interactive shell
#   petalinux-2022.2 petalinux-build  -> run a single command and exit
set -e
IMAGE="petalinux:2022.2"

# Start in the current directory if the container can see it
case "$PWD" in
  "$HOME"*|/data*) WORKDIR="$PWD" ;;
  *)               WORKDIR="$HOME" ;;
esac

# Only allocate a terminal if we are in one
TTY_FLAGS="-i"
if [ -t 0 ] && [ -t 1 ]; then TTY_FLAGS="-it"; fi

exec docker run --rm $TTY_FLAGS --init \
  --hostname petalinux-2022-2 \
  -e TERM \
  -e DISPLAY \
  -v /tmp/.X11-unix:/tmp/.X11-unix:ro \
  -v /etc/localtime:/etc/localtime:ro \
  -v "$HOME":"$HOME" \
  -v /data:/data \
  -w "$WORKDIR" \
  "$IMAGE" "$@"
```

What each line does:

| Option | Purpose |
|--------|---------|
| `--rm` | Throw the container away on exit (your files are on the host, so nothing is lost). |
| `-it` | Interactive terminal, so you get a usable shell and `petalinux-config` menus work. |
| `--init` | Ctrl-C and exit signals behave properly. |
| `-v "$HOME":"$HOME"` | **Your home directory (Vivado/Vitis projects) at the same path.** |
| `-v /data:/data` | The new drive: PetaLinux tools, installers, and projects. |
| `-v /etc/localtime...` | Container uses your host's time zone. |
| `-e DISPLAY`, `/tmp/.X11-unix` | Optional, lets X11 programs (xterm) open windows on your desktop. |
| `-w "$WORKDIR"` | Starts the shell in the directory you launched it from. |

Make it executable and put `~/bin` on your PATH:

```bash
chmod +x ~/bin/petalinux-2022.2
source ~/.profile        # Ubuntu adds ~/bin to PATH automatically if it exists
which petalinux-2022.2   # should print /home/<you>/bin/petalinux-2022.2
```

### Test the container

```bash
petalinux-2022.2
```

You should see a prompt like `(petalinux-2022.2)you@petalinux-2022-2:~$` and the
message `NOTE: PetaLinux not installed yet`. That's expected. Check:

```bash
cat /etc/os-release | head -2   # Ubuntu 20.04
id                              # same uid/gid as on the host
ls ~                            # your host home directory files!
ls /data/xilinx/installers      # your installer
ls -l /bin/sh                   # -> bash
exit                            # leave the container
```

---

## 5. Install PetaLinux 2022.2 (one time only)

Start the container and run the installer, pointing it at the folder on
`/data`:

```bash
petalinux-2022.2

# --- now inside the container ---
cd /data/xilinx/installers
./petalinux-v2022.2-*-installer.run --dir /data/xilinx/petalinux/2022.2 --platform "arm aarch64"
```

- `--platform` limits which architectures get installed, to save space:
  - `arm` = Zynq-7000
  - `aarch64` = Zynq UltraScale+ MPSoC / RFSoC / Versal
  - `microblaze` = MicroBlaze
  - Leave `--platform` off entirely to install everything.
- The installer shows several license agreements. Press `q` to leave each one,
  then type `y` to accept.
- Warnings about TFTP not being configured are harmless.

When it finishes, exit and start the container again so the entrypoint picks up
the new install:

```bash
exit
petalinux-2022.2
```

This time you should see `PetaLinux environment set to '/data/xilinx/petalinux/2022.2'`.
Verify:

```bash
echo $PETALINUX               # /data/xilinx/petalinux/2022.2
which petalinux-build         # /data/xilinx/petalinux/2022.2/tools/...
```

You never need to run the installer again, even if you rebuild the Docker image.

---

## 6. Everyday workflow: building a PetaLinux project

### 6a. On the host: export hardware from Vivado (as usual)

In Vivado: **File → Export → Export Hardware → Include bitstream**. This
writes e.g. `~/vivado/my_design/design_1_wrapper.xsa`. You can run Vivado and
Vitis on the host at the same time as the container.

### 6b. In the container: create, configure, and build

```bash
petalinux-2022.2            # start the container

cd /data/projects

# Option A: from a template (zynq = Zynq-7000, zynqMP = MPSoC, versal = Versal)
petalinux-create --type project --template zynqMP --name my_plnx

# Option B: from a Xilinx/board BSP
# petalinux-create --type project -s /data/xilinx/installers/<board>-v2022.2-final.bsp --name my_plnx

cd my_plnx

# Import the hardware from your home directory (same path as on the host)
petalinux-config --get-hw-description=$HOME/vivado/my_design/design_1_wrapper.xsa

# Optional extra configuration menus
petalinux-config -c kernel
petalinux-config -c rootfs

# Build (the first build takes 1–3+ hours and downloads a lot)
petalinux-build

# Create BOOT.BIN (ZynqMP example)
petalinux-package --boot --fsbl images/linux/zynqmp_fsbl.elf --u-boot images/linux/u-boot.elf \
  --pmufw images/linux/pmufw.elf --fpga images/linux/system.bit --force
```

For Zynq-7000, the boot packaging line is:

```bash
petalinux-package --boot --fsbl images/linux/zynq_fsbl.elf --fpga images/linux/system.bit --u-boot --force
```

Output files land in `/data/projects/my_plnx/images/linux/`. They're
visible from the host at the same path, ready to copy to an SD card.

> **Why put projects in `/data/projects` and not your home directory?** A
> single PetaLinux build directory is often 30–100 GB and you said your system
> drive is low on space. The container can still *read* the XSA from your home
> directory, as shown above.

### 6c. Running single commands without an interactive shell

The launcher also accepts a command:

```bash
cd /data/projects/my_plnx
petalinux-2022.2 petalinux-build
```

---

## 7. Worked example: ZCU102 Evaluation Board with a graphical desktop

This example builds Linux for the **ZCU102** with a **graphical desktop** instead
of only a serial command line. Output goes to a monitor on the board's
DisplayPort, with a USB keyboard and mouse. It uses:

- **The Xilinx ZCU102 BSP.** It already contains a working hardware design
  (XSA), so you don't need Vivado for this first build.
- **X11 with the Matchbox desktop.** This is the lightweight desktop that
  PetaLinux ships as a package group. It starts automatically at boot and
  includes a terminal, a file manager and an on-screen keyboard.
- **The root filesystem on the SD card (ext4).** A desktop is too big to load
  into RAM from `image.ub`, which is how the default command-line-only build
  works.

### 7a. What you need

| Item | Notes |
|------|-------|
| ZCU102 board + its power supply | |
| microSD card, 16 GB or larger | Everything on it will be erased. |
| **DisplayPort monitor** | The ZCU102 has DisplayPort, not HDMI. With an HDMI monitor, use an **active** DP→HDMI adapter. Passive adapters and cables often show nothing. |
| **USB OTG adapter** (micro-USB/micro-AB male → USB-A female) | The board's USB 3.0 port is micro-AB, not a full-size USB-A. |
| **Powered USB hub** + USB keyboard + USB mouse | The hub plugs into the OTG adapter. |
| micro-USB cable from the board's USB-UART port to your Ubuntu PC | Serial console. You'll want it to watch the boot and log in if the screen stays black. |
| Ethernet cable (optional) | For network access from the board. |

Download the **ZCU102 BSP for 2022.2** (`xilinx-zcu102-v2022.2-*.bsp`) and put
it in `/data/xilinx/installers/`. To find it:

1. Sign in to your AMD account at <https://www.xilinx.com/support/download.html>.
2. Choose the **Embedded Development** (PetaLinux) tab, then pick **2022.2** in
   the version list. Older releases are under **Archive**.
3. Scroll down past the installer to the **Board Support Packages** list and
   download **ZCU102 BSP (prod-silicon)**. Don't pick an "ES" (engineering
   sample) version. It's a large file (several GB).
4. The BSP's build number should match your installer's (for example both
   `...v2022.2-10141622...`).

### 7b. Create the project from the BSP

```bash
petalinux-2022.2                       # start the container

cd /data/projects
petalinux-create --type project -s /data/xilinx/installers/xilinx-zcu102-v2022.2-*.bsp --name zcu102_desktop
cd zcu102_desktop
```

### 7c. Put the root filesystem on the SD card

```bash
petalinux-config
```

In the menu (arrow keys to move, **Enter** to open, **Space** to select, **Esc
Esc** to go back):

1. **Image Packaging Configuration → Root filesystem type** → select **EXT4 (SD/eMMC/SATA/USB)**.
2. Check that **Device node of SD device** is `/dev/mmcblk0p2` (the 2nd partition of the SD card).
3. Leave with **Exit** and answer **Yes** to save.

### 7d. Add the graphical desktop (X11 + Matchbox)

```bash
petalinux-config -c rootfs
```

1. Go to **Petalinux Package Groups**.
2. Open **packagegroup-petalinux-x11** and select (`[*]`) **packagegroup-petalinux-x11**.
3. Open **packagegroup-petalinux-matchbox** and select **packagegroup-petalinux-matchbox**.
4. Exit and save.

> Tip: in any PetaLinux menu, press **`/`** and type `matchbox` to search.
> The search result shows the exact menu path.

If you'd rather skip the menus, add these two lines to
`project-spec/configs/rootfs_config`:

```
CONFIG_packagegroup-petalinux-x11=y
CONFIG_packagegroup-petalinux-matchbox=y
```

Then apply them:

```bash
petalinux-config -c rootfs --silentconfig
```

### 7e. Build

```bash
petalinux-build
```

The first build of a desktop image is large. Expect **2–4+ hours** and many GB
of downloads, unless you set up the offline sstate/downloads mirror in step 8.
Later builds are much faster. If the build stops on a network or fetch error,
run `petalinux-build` again. It continues where it left off.

### 7f. Package the boot files and SD card image

```bash
# 1) BOOT.BIN = first-stage bootloader + PMU firmware + ATF + FPGA bitstream + U-Boot
petalinux-package --boot --fsbl images/linux/zynqmp_fsbl.elf --u-boot images/linux/u-boot.elf \
  --pmufw images/linux/pmufw.elf --fpga images/linux/system.bit --force

# 2) A complete SD card image (FAT32 boot partition + ext4 root filesystem)
petalinux-package --wic
ls -lh images/linux/petalinux-sdimage.wic
```

If `images/linux/system.bit` doesn't exist, leave out the `--fpga ...` part.

### 7g. Write the SD card (on the HOST, not in the container)

Open a normal terminal on Ubuntu 24.04 (not the container). Insert the
microSD card and find its device name:

```bash
lsblk        # find the SD card by its size, e.g. /dev/sdc. Do NOT pick your SATA drives!
```

Unmount any partitions that Ubuntu auto-mounted, then write the image.
**Double-check `/dev/sdX`. `dd` will erase whatever disk you give it.**

```bash
sudo umount /dev/sdX?* 2>/dev/null
sudo dd if=/data/projects/zcu102_desktop/images/linux/petalinux-sdimage.wic \
        of=/dev/sdX bs=4M status=progress conv=fsync
sync
```

(If you prefer a GUI, **balenaEtcher** or **GNOME Disks → Restore Disk Image**
can write the `.wic` file too.)

### 7h. Set up the board and boot

1. **Power off** the ZCU102.
2. Set the boot mode switch **SW6 to SD boot**: positions 1–4 = **ON, OFF, OFF, OFF**.
   (Check this against the ZCU102 User Guide, UG1182, for your board revision.)
3. Insert the microSD card.
4. Connect the **DisplayPort monitor** and turn it on.
5. Connect **OTG adapter → powered USB hub → keyboard + mouse** to the USB 3.0 port.
6. Connect the **USB-UART** cable to your PC, then open a serial terminal on the
   host:
   ```bash
   sudo apt install -y picocom
   sudo usermod -aG dialout $USER     # one time only, then log out and back in
   picocom -b 115200 /dev/ttyUSB0     # the board shows up as ttyUSB0..3. The Linux console is usually ttyUSB0.
   ```
   (Exit picocom with **Ctrl-A, then Ctrl-X**.)
7. **Power on.**

What you should see:

- **Serial terminal:** U-Boot, then the Linux kernel booting, then a
  `zcu102_desktop login:` prompt. Log in as **`petalinux`**. The first time,
  you'll be asked to set a new password.
- **Monitor:** after about 30–60 seconds, the **Matchbox desktop** (application
  launcher with icons). Mouse and keyboard work. Open **Terminal** from the
  launcher to get a shell on the desktop.

### 7i. If something doesn't work

| Symptom | What to check |
|---------|---------------|
| Nothing on the serial port | Wrong `ttyUSBx`, so try the others. Check that SW6 is set to SD boot and the SD card was written to the right device. |
| Boots to a login prompt on serial, but the monitor stays black | The monitor must be connected **before** power-on. Use a native DP monitor or an **active** adapter. On serial, check `dmesg \| grep -i -E "dp\|drm\|zynqmp"` and `cat /var/log/Xorg.0.log`. |
| Monitor works but keyboard/mouse don't | On serial, run `lsusb` and `dmesg \| grep -i usb`. Use a **powered** hub and a proper OTG adapter (not a plain charge cable). |
| Kernel panic: "unable to mount root fs" | Step 7c wasn't saved (rootfs type must be EXT4, device `/dev/mmcblk0p2`). Rebuild and re-create the `.wic`. |
| Desktop is very slow | Normal for the first boot (it sets things up once). Later boots are faster. |

### 7j. Next step: use your own Vivado design instead of the BSP's

Once the BSP example works, you can switch the same project to your own
hardware:

1. In Vivado, start from the **ZCU102 board preset** (Zynq UltraScale+ MPSoC
   block → *Run Block Automation → Apply Board Preset*). This keeps
   **DisplayPort** and **USB 0** enabled with the right pins and clocks.
   Without them, the desktop has no screen or keyboard.
2. Export hardware **including bitstream** to your home directory.
3. In the container:
   ```bash
   cd /data/projects/zcu102_desktop
   petalinux-config --get-hw-description=$HOME/vivado/<your_project>/<design>_wrapper.xsa
   petalinux-build
   ```
   Then repeat 7f–7h.

### 7k. Add a package to the board (example: `linuxptp`)

PetaLinux is **not** like Ubuntu. The board has no `apt` and no online
package server. Yocto builds everything on the board from source, on your PC.
So adding a package means three things:

- turn it on in the project config,
- rebuild (only the new parts get built, so it takes minutes, not hours),
- update the SD card.

All commands below run **in the container**, in the project folder:

```bash
cd /data/projects/zcu102_desktop
```

**1. Check that a recipe exists and builds.** `linuxptp` comes from the
`meta-oe` layer that ships with PetaLinux.

```bash
petalinux-build -c linuxptp
```

If it says `Nothing PROVIDES 'linuxptp'`, the name is wrong or the layer is
missing. Search with `find components/yocto -name '*ptp*.bb'`.

**2. Add it to the image.** PetaLinux only shows extra packages in the menu
after you list them in `user-rootfsconfig`:

```bash
echo 'CONFIG_linuxptp' >> project-spec/meta-user/conf/user-rootfsconfig
petalinux-config -c rootfs
```

In the menu, go to **user packages**, select (`[*]`) **linuxptp**, then exit
and save.

If you'd rather skip the menu, run this instead of `petalinux-config -c rootfs`:

```bash
echo 'CONFIG_linuxptp=y' >> project-spec/configs/rootfs_config
petalinux-config -c rootfs --silentconfig
```

The `user-rootfsconfig` line is still needed in both cases.

> `ethtool` is useful for checking PTP hardware support. If it isn't on the
> board yet, add it the same way: `CONFIG_ethtool` in `user-rootfsconfig`,
> then enable it under **user packages**.

**Also worth adding while you're here:**

- **The sample PTP config files.** These are in a separate package. Use the
  exact name from the start of the `.rpm` file name in
  `build/tmp/deploy/rpm/cortexa72_cortexa53/`, for example
  `linuxptp-configs`:
  ```bash
  echo 'CONFIG_linuxptp-configs' >> project-spec/meta-user/conf/user-rootfsconfig
  ```
  Then enable it under **user packages** too.
- **`rpm` / `dnf` on the board**, so you can install `.rpm` files later without
  rewriting the card. In `petalinux-config -c rootfs`, go to **Image Features**
  and select **package-management**. Can't find it? Press `/` and search for
  `package-management`. This adds the `rpm` and `dnf` commands and the
  package database.

**3. Rebuild and confirm it's in the root filesystem.**

```bash
petalinux-build
grep -i ptp images/linux/rootfs.manifest      # should list linuxptp (and linuxptp-configs)
grep -E '^(rpm|dnf) ' images/linux/rootfs.manifest   # if you turned on package-management
```

**4. Update the SD card.** Repeat **7f** (`petalinux-package --wic` is the part
that matters), then **7g** to write the card again.

> **Quick test without rewriting the card:** step 1 also built an installable
> package at `build/tmp/deploy/rpm/cortexa72_cortexa53/linuxptp-*.rpm`. Copy it
> to the board, for example with `scp` over Ethernet or a USB stick. Then
> install it with `sudo rpm -ivh linuxptp-*.rpm`. This only works if your image
> was built with **package-management** (see step 2). The SD root filesystem is ext4, so it stays installed after
> a reboot. It **is** lost the next time you write a new `.wic`, so still do
> step 2 to make it permanent.

**5. Try it on the board** (serial console or desktop Terminal):

```bash
ethtool -T eth0        # look for hardware-transmit, hardware-receive and "PTP Hardware Clock: 0"
sudo ptp4l -i eth0 -m -H                              # hardware timestamping, prints the offset to the master
sudo phc2sys -s eth0 -c CLOCK_REALTIME -w -m          # in a 2nd shell: steer the system clock from the PTP clock
```

If `ethtool -T` shows only *software* timestamping, use `ptp4l -S` for now.
Then check the kernel option: run `petalinux-config -c kernel`, press `/` and
search for `MACB_USE_HWSTAMP`. It must be `y`. If you change it, run
`petalinux-build`, then repeat steps 4–5.

---

## 8. Optional extras

### Speed up builds with Xilinx's offline sstate and downloads

Xilinx publishes "sstate-cache" and "downloads" tarballs for 2022.2 on the same
download page as the installer. Extract them to e.g.
`/data/xilinx/sstate/2022.2/`. Then in `petalinux-config` → **Yocto Settings**:

- **Add pre-mirror url** → `file:///data/xilinx/sstate/2022.2/downloads`
- **Local sstate feeds settings** → `/data/xilinx/sstate/2022.2/aarch64` (or `arm`)

This can cut first-build time from hours to tens of minutes and reduces
internet downloads.

### GUI windows (xterm / devshell)

`petalinux-build -c <recipe> -x devshell` wants to open a terminal. Either:

- Allow X11 from the container once per login on the host:
  `xhost +SI:localuser:$USER`. The launcher already passes `DISPLAY`.
- Or, inside the container, use tmux/screen instead: `export OE_TERMINAL=tmux`

### Adding tools to the container (the Docker image on your PC)

This is about tools for the **build machine**. To add software to the
**board**, see step 7k.

Changes made with `sudo apt install` inside the container **disappear on exit**
(because of `--rm`). To add a package permanently, add it to the `apt-get
install` list in the `Dockerfile` and rebuild with the same `docker build`
command from step 3c.

---

## 9. Docker command cheat sheet

| Command | What it does |
|---------|--------------|
| `petalinux-2022.2` | Start a shell in the PetaLinux container |
| `exit` or Ctrl-D | Leave the container |
| `docker ps` | List running containers |
| `docker ps -a` | List all containers, including stopped ones |
| `docker images` | List images |
| `docker system df` | Show how much space Docker is using |
| `docker system prune` | Delete stopped containers and unused build cache (safe, doesn't touch `/data/projects`) |
| `docker rmi petalinux:2022.2` | Delete the image. Rebuild it with step 3c. PetaLinux on `/data` is untouched. |
| `docker exec -it <container-name> bash` | Open a **second** shell in an already running container (get the name from `docker ps`) |

---

## 10. Troubleshooting

| Problem | Fix |
|---------|-----|
| `permission denied ... /var/run/docker.sock` | You haven't logged out and back in after `usermod -aG docker $USER`. |
| `docker info` shows `Docker Root Dir: /var/lib/docker` | `/etc/docker/daemon.json` is missing or has a typo. Fix it, then `sudo systemctl restart docker`. |
| Files created in the container are owned by root or another UID | The image was built without the `--build-arg` lines. Rebuild using step 3c exactly. |
| `$PETALINUX` shows `/usr/bin/bash` (or another wrong path) and `petalinux-*` commands are "not found" | `settings.sh` uses its first argument as the install folder. When it's sourced from a script with no arguments, it picks up that script's own arguments (`/bin/bash`). Use the `entrypoint.sh` from step 3b, which passes the folder explicitly (`source "$PLNX_SETTINGS" "$PLNX_DIR"`). Then **rebuild the image** (step 3c). Editing `entrypoint.sh` alone changes nothing until you rebuild. |
| `xsct` prints "Xvfb is not available on the system" | `xsct` needs a virtual X display (Xvfb) when it can't use your real display. Make sure `xvfb` and `x11-utils` are in the Dockerfile's `apt-get install` list, then rebuild the image (step 3c). |
| Build fails in `device-tree do_configure` with `xsct: command not found` (exit 127) | Bitbake finds `xsct` through `$XSCT_TOOLCHAIN`, which `settings.sh` sets. Inside the container, `echo $XSCT_TOOLCHAIN` must print `/data/xilinx/petalinux/2022.2/tools/xsct`. If it doesn't, fix `entrypoint.sh` as in the row above, rebuild the image, then run `petalinux-config --silentconfig` and build again. |
| "WARNING: This is not a supported OS" when the container starts | Harmless. The current `ubuntu:20.04` image is 20.04.6, a point release newer than the ones PetaLinux 2022.2 lists. |
| Installer says "Cannot install as root" | You're root in the container. Check `whoami`. The image must be built with your user (step 3c). |
| Installer fails writing to `/data/xilinx/petalinux/2022.2` | `sudo chown -R $USER:$USER /data/xilinx` on the host. |
| Locale or "Please use a UTF-8 locale" errors | Make sure `LANG`/`LC_ALL` weren't overridden. Run `locale` inside the container, which should show `en_US.UTF-8`. |
| `petalinux-config` menu is garbled or doesn't appear | Make the terminal window at least 80×24. Make sure you started with the launcher (it passes `-it` and `TERM`). |
| Host `~/.bashrc` sources Vivado's `settings64.sh` and causes errors or conflicts in the container | Your home is shared, so the container runs your `.bashrc` too. Wrap that line: `if [ ! -f /.dockerenv ]; then source /tools/Xilinx/Vivado/2022.2/settings64.sh; fi` |
| Build error mentioning `unshare` or "user namespaces" | Add `--security-opt seccomp=unconfined` to the `docker run` line in the launcher. |
| Out of space during build | Check `df -h /data`. Delete `build/tmp` in old projects (`petalinux-build -x mrproper` cleans a project completely). |
| `/data/docker` appeared on the system drive after a reboot | `/data` didn't mount. Check `/etc/fstab`, and confirm the step 2d override exists. |

---

## Quick reference: the whole setup in order

1. Format the new drive as ext4, mount it at `/data` via `/etc/fstab`, and create the folders (step 1).
2. Create `/etc/docker/daemon.json` with `data-root: /data/docker` (2a).
3. Install Docker CE, add the `RequiresMountsFor=/data` override, add yourself to the `docker` group, and log out and back in (2b–2e).
4. Write `Dockerfile` and `entrypoint.sh`, then `docker build ... -t petalinux:2022.2 .` (step 3).
5. Create the `~/bin/petalinux-2022.2` launcher (step 4).
6. Inside the container, run the PetaLinux installer with `--dir /data/xilinx/petalinux/2022.2` (step 5).
7. Daily use: `petalinux-2022.2`, then `cd /data/projects/...`, then the usual `petalinux-*` commands (step 6).
8. ZCU102 with a desktop: BSP project, EXT4 rootfs, X11 + Matchbox package groups, build, `petalinux-package --boot` and `--wic`, `dd` to SD, boot from SD (step 7).
