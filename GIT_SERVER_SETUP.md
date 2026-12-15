# Private git server on the Ubuntu 24.04 box

Goal: edit on the Windows PC, `git push` to the Ubuntu 24.04 machine, and `git pull` / `git clone`
from the 24.04 build machine and the 18.04 Vitis machine.

There is no "git server software" to install. A git server is just **a bare repository in a
folder on the Ubuntu box, reached over SSH**. Nothing else (no daemon, no web UI) is needed.

Names used below (change them if yours differ):

| Thing | Value |
|---|---|
| Ubuntu 24.04 user / host | `cduey` @ `CD-HP-FLEX-UBUNTU` (use its IP address if the name does not resolve from the PC) |
| Bare repo on the server | `/home/cduey/git/adi_hdl_ptp.git` |
| Branch we work on | `ptp-10g-work` (made from `hdl_2022_r2`; ADI's branch stays untouched) |
| Remote name on the PC | `ubuntu` (the existing `origin` = GitHub/ADI stays as the "upstream") |

---------------------------------------------------------------------------------------------

## Part 1. Ubuntu 24.04: create the server repo

```bash
sudo apt update
sudo apt install -y git openssh-server
sudo systemctl enable --now ssh          # make sure SSH is running
hostname -I                              # note the IP address, in case the host name does not resolve

mkdir -p ~/git
git init --bare --initial-branch=ptp-10g-work ~/git/adi_hdl_ptp.git
```

That is the whole server. (A *bare* repo has no working files, only history. Never edit files inside it.)

---------------------------------------------------------------------------------------------

## Part 2. PC: password-less SSH to the Ubuntu box (once)

Windows 10/11 already has OpenSSH. In **PowerShell**:

```powershell
ssh-keygen -t ed25519                    # press Enter for all questions (empty passphrase is fine on a lab LAN)

# install the public key on the server (asks for your Ubuntu password this one time)
type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh cduey@CD-HP-FLEX-UBUNTU "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"

ssh cduey@CD-HP-FLEX-UBUNTU "echo it works"     # must print "it works" with no password prompt
```

Do the same thing from the 18.04 machine later (Part 6), running `ssh-keygen` + `ssh-copy-id` there.

---------------------------------------------------------------------------------------------

## Part 3. PC: prepare the existing repo

`C:\fpga_work\ADI_HDL` is already a git repo (ADI's history, branch `hdl_2022_r2`). I already
updated `.gitignore` and `.gitattributes` in it (see Part 7 for what they do), and set two local
options that remove the noise you saw in `git status`:

```powershell
cd C:\fpga_work\ADI_HDL
git config core.fileMode false     # ~350 "modified" library files were only Linux exec-bit differences
git config core.autocrlf false     # keep LF everywhere; never rewrite line endings
git config user.name  "Chuck Duey" # already set on this PC, shown for the other machines
git config user.email "charles.duey@keysight.com"
```

Now `git status --short` should list only **7 modified** files and a handful of untracked folders
(all of them real work of yours):

```
 M .gitattributes
 M .gitignore
 M projects/ad9083_evb/zcu102/Makefile
 M projects/ad9083_evb/zcu102/system_bd.tcl
 M projects/ad9083_evb/zcu102/system_constr.xdc
 M projects/ad9083_evb/zcu102/system_top.v
 M projects/common/zcu102/zcu102_system_constr.xdc
?? DeviceTreeBoot/    ?? HANDOFF_PTP.md    ?? REBUILD_GUIDE_PTP.md    ?? ZCU102-PTP/
?? projects/ad9083_evb/zcu102/ (glue .v files, sfp_10g_ptp_bd.tcl, guide)
```

If you see hundreds of modified files, `core.fileMode` was not set; re-run the line above.

### Bring over the stock device tree (it only exists on the Ubuntu box)

`stock_system.dtb` is the starting point of every device-tree build, so it is the one `.dtb` that
we *do* keep in git (see the `!DeviceTreeBoot/stock_system.dtb` line in `.gitignore`):

```powershell
scp cduey@CD-HP-FLEX-UBUNTU:ADI_HDL/DeviceTreeBoot/stock_system.dtb C:\fpga_work\ADI_HDL\DeviceTreeBoot\
```

---------------------------------------------------------------------------------------------

## Part 4. PC: first commit and push

```powershell
cd C:\fpga_work\ADI_HDL
git switch -c ptp-10g-work                       # new branch from hdl_2022_r2

# add exactly our work, not "git add ." (be deliberate the first time)
git add .gitignore .gitattributes
git add projects/ad9083_evb/zcu102 projects/common/zcu102/zcu102_system_constr.xdc
git add DeviceTreeBoot ZCU102-PTP HANDOFF_PTP.md REBUILD_GUIDE_PTP.md GIT_SERVER_SETUP.md

git status --short                               # review: no .bit/.xsa/.log/.dtb(except stock)/BOOT.BIN
git commit -m "ZCU102+AD9083: 10G SFP0 with IEEE-1588 timestamping, DT overlays, kernel patches, tools"

git remote add ubuntu cduey@CD-HP-FLEX-UBUNTU:git/adi_hdl_ptp.git
git push -u ubuntu ptp-10g-work
```

The path after the colon is relative to the home folder on the server (`~/git/adi_hdl_ptp.git`).
The first push uploads ADI's full history (about 150-190 MB), so it takes a minute; later pushes are tiny.

Check it landed:

```powershell
git ls-remote ubuntu
```

(You can also push ADI's original branch for reference: `git push ubuntu hdl_2022_r2`.)

### Day-to-day on the PC

```powershell
git status --short
git add <files>                    # or: git add -A projects/ad9083_evb/zcu102 DeviceTreeBoot ZCU102-PTP
git commit -m "what and why"
git push                           # (upstream was set with -u)
```

---------------------------------------------------------------------------------------------

## Part 5. Ubuntu 24.04 build machine: get the work

Your current `/home/cduey/ADI_HDL` is a copy of the PC folder plus build output. Keep it for now as a
backup and use a clean clone for building:

```bash
cd ~
mv ADI_HDL ADI_HDL_old_$(date +%Y%m%d)          # keeps the old build output; delete when happy
git clone -b ptp-10g-work ~/git/adi_hdl_ptp.git ADI_HDL    # same machine: a plain path works, no SSH
cd ADI_HDL
git config core.fileMode true                    # Linux: real exec bits are fine here
git log --oneline -3
```

From now on the flow is:

```bash
# PC:      git push
# Ubuntu:  cd ~/ADI_HDL && git pull
```

**Always rebuild from a pulled tree**, and build products (`.bit`, `.xsa`, `BOOT.BIN`, `*.dtbo`, `*.dtb`) stay
on the Ubuntu box. If you *edit* something on Ubuntu (for example a quick fix to a `.dtso`), commit and
push it from there so the PC does not fall behind:

```bash
git add -A DeviceTreeBoot projects/ad9083_evb/zcu102
git commit -m "fix on ubuntu: ..."
git push                                         # pushes to ~/git/adi_hdl_ptp.git
# then on the PC:  git pull
```

If the PC and Ubuntu both changed the same file you get a merge; `git pull --rebase` keeps history linear.

---------------------------------------------------------------------------------------------

## Part 6. Ubuntu 18.04 (Vitis) machine

```bash
# once: SSH key to the 24.04 box
ssh-keygen -t ed25519
ssh-copy-id cduey@CD-HP-FLEX-UBUNTU

# clone (18.04 ships git 2.17: use "git checkout", not "git switch")
git clone -b ptp-10g-work cduey@CD-HP-FLEX-UBUNTU:git/adi_hdl_ptp.git ~/ADI_HDL
cd ~/ADI_HDL
git pull                       # whenever the PC has pushed
```

The 18.04 box only needs `DeviceTreeBoot/bootgen_sysfiles` inputs and the `.xsa` for `BOOT.BIN`; copy the
`.xsa`/`.bit` from the 24.04 build with `scp` (they are deliberately not in git).

Optional: if the host name does not resolve, add to `~/.ssh/config` on the PC / 18.04 box:

```
Host ubuntu24
    HostName 192.168.x.y
    User cduey
```

and then use `ubuntu24:git/adi_hdl_ptp.git` as the remote path.

---------------------------------------------------------------------------------------------

## Part 7. What the ignore rules do

ADI's own `.gitignore` already hides Vivado output (`*.runs`, `*.srcs`, `*.cache`, `*.gen`, `*.hw`,
`*.xsa`, `*.log`, `*.jou`, `*.bin`, `.Xil`, `*.txt`, ...). I appended a block for our work:

| Ignored | Why |
|---|---|
| `*.bit`, `*.elf`, `*.tgz`, `*.tar*` | 12 MB bitstreams and boot ELFs are build products |
| `*.dtb`, `*.dtbo` (except `DeviceTreeBoot/stock_system.dtb`) | rebuilt from the `.dtso` in seconds; a **stale** `.dtbo` caused your TCP failure (see below) |
| `bootgen_new/`, `bootgen_v2/`, `bootgen_sysfiles/`, `ws/` | BOOT.BIN work folders and the xsct workspace |
| `DeviceTreeBoot/running.dts`, `system.dts`, `zcu102-ad9083.dts` | decompiled captures, reference only |
| `__pycache__/`, `*.pyc`, `.vscode/`, `.cursor/`, `*~`, `*.swp` | editor/Python junk |
| `linux/`, `linux-*/` | in case a kernel tree is ever unpacked in the repo |
| `/vivado*.jou`, `/vivado*.log` | Vivado leftovers in the repo root |

`.gitattributes` forces **LF** for `*.sh *.py *.patch *.dts *.dtso *.mk *.md *.bif` (a CRLF patch will
not `git apply` on Linux) and marks `*.dtb *.dtbo *.bit *.xsa *.elf *.bin` as binary.

Check why something is or is not ignored:

```bash
git check-ignore -v path/to/file
```

Things that are tracked on purpose: the `.dtso` overlays, `kernel_patches/*.patch`, the glue `.v`,
`sfp_10g_ptp_bd.tcl`, `ZCU102-PTP/*.py`, and the guides.

If you ever want to keep a *milestone* bitstream/BOOT.BIN, do not commit it to the normal history: make
a tag and copy the files to a folder outside the repo, or force-add into a separate branch
(`git add -f`). Git is bad at binaries that change every build (each version is stored forever).

---------------------------------------------------------------------------------------------

## Part 8. Backup and housekeeping

* The server repo is a single folder: `~/git/adi_hdl_ptp.git`. Back it up with
  `tar czf ~/adi_hdl_ptp_backup.tgz -C ~/git adi_hdl_ptp.git`.
* Permissions: only `cduey` can write because only `cduey` has SSH access. No extra setup needed.
* Undo a bad local edit of **one** file: `git restore path/to/file`.
* See what changed between two machines: `git log --oneline --graph --all`.
* Never run `git add .` at the top of this repo after a Vivado build; use explicit paths
  (the ignore rules are a safety net, not a substitute).
