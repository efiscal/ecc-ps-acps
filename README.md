# ECC S/P v1.2 INSTALLATION MANUAL

**English** · [Română](README.ro.md) · [Русский](README.ru.md) · [Українська](README.uk.md)

**Official manual (PDF):** [English](docs/ECC-SP-v1.2-Manual-EN.pdf) · [Română](docs/ECC-SP-v1.2-Manual-RO.pdf) · [Русский](docs/ECC-SP-v1.2-Manual-RU.pdf) · [Українська](docs/ECC-SP-v1.2-Manual-UA.pdf)

> The scripts write in **English** by default; they also speak Romanian, Russian and Ukrainian: `sudo ./bin/lang.sh ro|ru|uk` (section [7.1](#71-language-of-the-messages)).

---

## System Requirements

| Requirement | Description |
| --- | --- |
| Operating System | RockyLinux min. 9 / RHEL min. 9 / CentOS min. 9 / Ubuntu min. 22.04 or another distribution/version that supports the minimum Docker version |
| Docker Engine | Minimum version: **27.5.1** |
| Required packages | `zip`, `git`, `jq` |
| Technical Parameters | CPU (AMD64/ARM64 min. 6 cores / 3000 MHz), RAM 16 GB, Disk Storage: min. 300 GB, Port 8443/TCP & 8443/UDP |
| Experience | Minimum: System Administrator |

---

## SHA-256 Checksums

| Architecture | SHA-256                                                            |
| ------------ | ------------------------------------------------------------------ |
| LINUX/AMD64  | `8833dbb9358d8750e61502d19efe1dae2ea45b4a75052441e4dec07db24ae7f0` |
| LINUX/ARM64  | `04c645cccf31f79aeab30bf468faa7016a3850ffd2e79d2b8b2884e88753be1a` |

---

## Preparing the Operating System

The OS can run in several ways:

- By installing the Linux operating system itself on the hardware.
- By running a **WSL** (Windows Subsystem for Linux) distribution such as Ubuntu or RockyLinux inside Windows (you can install it from the Microsoft Store).
- By virtualizing the Linux system on a hypervisor.

---

## Installation and Launch Steps

### 1. Install Docker Engine

Install Docker Engine from the official site (minimum version: **27.5.1**):

> [Install Docker Engine](https://docs.docker.com/engine/install/)

### 2. Enable AutoStart + Reboot

After the installation, we recommend enabling AutoStart and rebooting the OS, so that the firewall rules (iptables) are applied correctly.

```sh
systemctl enable docker --now
```

### 3. Check Docker

After the reboot, make sure the Docker service works correctly:

```sh
systemctl status docker
```

### 4. Install the required tools

**RockyLinux / RHEL / AlmaLinux / CentOS / Fedora:**

```sh
dnf install git zip jq -y
```

or

```sh
yum install git zip jq -y
```

**Ubuntu:**

```sh
apt update && apt install git zip jq -y
```

### 5. Clone the project

Clone the project from GitHub, or download it by opening the same link in a browser:

```sh
git clone --depth 1 -b v1.2 https://github.com/efiscal/ecc-ps-acps.git ecc-sp
```

### 6. Enter the folder

```sh
cd ecc-sp
```

### 7. Available commands

From inside the cloned folder, you can run the following commands:

| Action                                          | Command                 |
| ----------------------------------------------- | ----------------------- |
| Create and start ECC (in the background)        | `./bin/start.sh`        |
| Stop ECC (without removing the resources)       | `./bin/stop.sh`         |
| Restart ECC (without removing the resources)    | `./bin/restart.sh`      |
| Destroy the ECC resources completely            | `./bin/destroy.sh`      |
| Destroy ECC completely + the data volumes       | `./bin/destroy-data.sh` |
| Back up ECC (data + configuration)              | `./bin/backup.sh`       |
| Restore ECC from a backup                       | `./bin/restore.sh`      |
| Check for updates (changes nothing)             | `sudo ./bin/update.sh`  |
| Update ECC (backup, maintenance, rollback)      | `sudo ./bin/update.sh apply` |
| Update only this package (GitHub)               | `./bin/git-update.sh`   |
| Diagnosis: why ECC does not start               | `sudo ./bin/diag.sh`    |
| ECC Manager: the state and these commands in a menu | `sudo ./bin/manager.sh` |
| Language of the messages (EN, RO, RU, UK)       | `./bin/lang.sh`         |
| Generate the SHA-256 checksum                   | `./bin/checksum.sh`     |

#### 7.1. Language of the messages

The scripts write in **English** by default and also speak Romanian (`ro`), Russian (`ru`) and Ukrainian (`uk`).

| Action                                                      | Command                          |
| ----------------------------------------------------------- | -------------------------------- |
| The current language and where it comes from                | `./bin/lang.sh`                  |
| Choose the language for this folder (saved in `.ecc-lang`)  | `sudo ./bin/lang.sh ro`          |
| Back to English (deletes `.ecc-lang`)                       | `sudo ./bin/lang.sh --reset`     |
| Another language for one command only                       | `sudo ./bin/update.sh --lang ru` |

The language is taken, in this order: from the `--lang` option, from the `ECC_LANG` environment variable, from the `.ecc-lang` file in the project folder; otherwise English. `./bin/git-update.sh` keeps `.ecc-lang`. The history in `.ecc-update/history.log` always stays in English, so that support can read it.

#### 7.2. What you see while a command runs

- Every line starts with the server's local time, `[HH:MM:SS]`.
- A step that takes a while shows a live line: a spinning indicator, what is being done and the seconds elapsed (`⠼ ... 0:04`). When the step ends, the line becomes its result, with the time it took.
- With `backup`, `restore`, `update.sh apply` and `rollback`, each step ends with “Step took …”, and at the end a table shows the duration of each step and the total.
- Without a terminal (cron, output redirected to a file) there is no live line: each step is written as a plain line, so that the log stays easy to read.

```text
[15:57:11] ==> 6. Backup (ECC enters maintenance and stops)
[15:57:14]   ✔ The volumes are measured (2 s).
[15:57:27]   ✔ ECC entered maintenance (the key in Redis): new requests get 503 (3 s).
[15:57:31]   ⠼ Stopping the database (CockroachDB closes its files)... 0:04
...
[15:59:47] ==> Durations
           1. The state now, for the rollback            13 s
           3. The ECC version                            3 s
           4. The new images (ECC keeps running)         13 s
           5. What changes                               0 s
           6. Backup (ECC enters maintenance and stops)  56 s
           7. Starting the new version (in maintenance)  1 min 02 s
           8. The end of maintenance                     38 s
           Total                                         3 min 06 s
```

#### 7.3. ECC Manager: everything on one screen

`sudo ./bin/manager.sh` opens **ECC Manager**, a menu in the terminal: the state of ECC at the top (version, services, API, maintenance, the last backup, free disk space), the commands of the table above on the left, and on the right the services, their logs, the backups and the history of operations.

```sh
sudo ./bin/manager.sh             # the menu
sudo ./bin/manager.sh status      # the state once, as text (exit code 0: every service runs)
./bin/manager.sh help             # the help (downloads and changes nothing)
```

- The script downloads the `ecc-manager` tool from the registry set in `.env` (`REGISTRY_DOMAIN`) and installs it as `/usr/local/bin/ecc-manager`; each start takes the newest version (`--no-pull` runs the one installed).
- Keys: `↑ ↓` choose, `Enter` runs or opens, `Tab` moves between the menu and the list, `Esc` goes back, `r` reads the state again, `L` changes the language, `?` shows all the keys, `q` quits.
- By itself it only reads. Each command runs this package's script in the terminal, with that script's own questions; at the end, `Enter` brings the menu back. The commands that stop or change ECC ask for a confirmation first, and deleting the data asks for the project's name.
- It speaks the language of the scripts (7.1).
- It works on the ECC of its own folder; with several ECCs on one server, see [Several ECCs on one server](#several-eccs-on-one-server).

### 8. Install the licence

After you start the system for the first time with `./bin/start.sh`, you need to install the licence that **Fiscal Partner** issued to you. Have the licence on your local disk, then upload it through the browser:

```text
https://127.0.0.1:8443
```

### 9. Backup and restore

The scripts `./bin/backup.sh` and `./bin/restore.sh` save and restore the Docker volumes with the system's data (`app` and `db`), together with the configuration (`docker-compose.yml`, `.env` and the `docker/` folder).

> **Warning:** ECC is stopped while the backup runs and while the volumes are restored, so that the database is saved in a consistent state, and it is restarted automatically at the end. Before it stops, ECC enters **maintenance**: new requests get the answer 503 (“come back later”), and the background services (receipts to SFS, SMS, e-mail) finish the work they have in progress, so that nothing is interrupted halfway. After the start, ECC leaves maintenance only once its services have passed the checks. Plan these operations outside working hours.

The scripts use the Docker image `alpine`, which is pulled automatically from Docker Hub on the first run.

#### 9.1. Backup

```sh
./bin/backup.sh
```

By default, the backup is saved in the project's `./backups` folder. To save it elsewhere (for example, on an external disk), use the `-d` / `--dir` option or the `BACKUP_DIR` variable. Relative paths are taken from the project folder.

```sh
./bin/backup.sh -d /mnt/backup/ecc
```

or

```sh
BACKUP_DIR=/mnt/backup/ecc ./bin/backup.sh
```

What the script does:

1. Checks that there is enough free space on the disk. If there is not, it stops **before** stopping ECC.
2. Saves the current configuration: `docker-compose.yml`, `.env`, the `docker/` folder and the versions of the images that run.
3. Puts ECC into maintenance and waits for the background services to finish the work they have in progress.
4. Stops ECC (usually 10–20 s: the database is stopped cleanly and closes its files), archives the `app` and `db` volumes into `.tar.gz` files and checks the integrity of each archive.
5. Starts ECC again, still in maintenance, checks it, then takes it out of maintenance. If an error occurs after the stop, it tries to restart ECC automatically.

Each backup is saved in a separate subfolder, named after the date and time it was made (`YYYYMMDD-HHMMSS`):

```text
backups/
└── 20261009-143000/
    ├── app-20261009-143000.tar.gz
    ├── db-20261009-143000.tar.gz
    └── config/
        ├── docker-compose.yml
        ├── .env
        ├── docker/
        ├── containers-20261009-143000.json
        ├── compose-config-20261009-143000.json
        ├── ecc-info.env
        └── images.tsv
```

`ecc-info.env` keeps the version of ECC that made the backup, and `images.tsv` the image of each service: the restore compares them with the version installed now.

Old backups are not deleted automatically. Remove the subfolders you no longer need by hand.

> **Security:** the backup contains all the system's data and the `.env` file. Keep it in a safe place, with restricted access.

#### 9.2. Restore

```sh
./bin/restore.sh
```

Without arguments, the script lists the available backups (the most recent first) and asks you to choose one. You can give the backup you want directly and, optionally, the folder it is in:

```sh
./bin/restore.sh 20261009-143000
```

```sh
./bin/restore.sh -d /mnt/backup/ecc 20261009-143000
```

The restore is interactive:

1. The script asks for a separate confirmation for each item: the `app` volume, the `db` volume, `docker-compose.yml`, `.env` and the `docker/` folder. The default answer is **NO**; type `y` to restore that item.
2. The selected archives are checked before any change. If an archive is corrupt, the restore stops without changing anything. If the backup was made by a newer ECC version than the one installed, the script warns you and asks for confirmation.
3. Before the restore, the script offers a backup of the current state (default **YES**, press `Enter`). We recommend accepting it: if you chose the wrong backup, you can go back to the previous state.
4. For the volumes: ECC enters maintenance and is stopped, the volume's content is **completely replaced** with the one from the backup, then ECC is started in maintenance, checked and taken out of maintenance. ECC stays in maintenance from the safety backup until the end, so no request is lost in between.
5. For the configuration files: the current version is kept alongside, with the suffix `.bak-<backup>` (for example `.env.bak-20261009-143000`), before it is overwritten.

All the questions are asked before the first change.

If you restored configuration files, the running containers still use the old configuration. Apply the restored configuration safely (backup, maintenance, checks, rollback on an error) with:

```sh
sudo ./bin/update.sh apply
```

> This command may recreate the containers with the image versions of the restored configuration.

For the full list of options:

```sh
./bin/backup.sh --help
./bin/restore.sh --help
```

### 10. Diagnosis: why ECC does not start

If ECC does not start (`core-prepare` stays at “Waiting” or keeps restarting, and the services stay “Created”), run from the project folder:

```sh
git pull
sudo ./bin/diag.sh
```

The script pulls the `ecc-diag` tool from the registry set in `.env` (`REGISTRY_DOMAIN`), copies it to `/usr/local/bin/ecc-diag` and checks the ECC of this folder: the containers, `core-prepare`, Redis, the database, the disk, the memory, the clock and the network. At the end it shows the verdict: why `core-prepare` is stuck and what to do.

> The tool only reads: it does not start, stop or change anything in ECC.

| Action                                                              | Command                        |
| ------------------------------------------------------------------- | ------------------------------ |
| Check and verdict (a few seconds)                                   | `sudo ./bin/diag.sh`           |
| Watch the start live, to the end (Ctrl+C only stops watching)       | `sudo ./bin/diag.sh watch`     |
| Full report for support, in a file                                  | `sudo ./bin/diag.sh report`    |
| Without pulling, with the tool already installed                    | `sudo ./bin/diag.sh --no-pull` |
| Another ECC on this server, by its name ([several ECCs](#several-eccs-on-one-server)) | `sudo ./bin/diag.sh -p NAME` |
| Help (pulls nothing and changes nothing)                            | `./bin/diag.sh help`           |

Everything `diag.sh` prints is also saved in a file, `/tmp/ecc-diag-<server>-<date-time>.log`, so that you can open it and copy from it as needed (for example `less /tmp/ecc-diag-…log`, with `sudo` if needed). The exact path is shown at the end, together with how long the diagnosis took.

The report (`ecc-diag-<server>-<date>.txt`, in the folder where you run the command) and the file in `/tmp` contain no passwords; send them to support@fiscalpartner.md.

### 11. Updating ECC

The first time, if the folder does not have `bin/update.sh` yet, get the new scripts with:

```sh
git pull
```

Then, from the project folder:

```sh
sudo ./bin/update.sh
```

With no other arguments, the script **only checks** and changes nothing: it shows the ECC version that runs and the newest one available in the registry, each image (`proxy`, `db`, `kv`), whether the package on GitHub has anything new, the state of the services, the maintenance, the last backup and the free space. At the end it says whether there is an update.

The update itself:

```sh
sudo ./bin/update.sh apply
```

What it does, in order:

1. Saves the current state (the configuration and the image of each service) in `.ecc-update/updates/<date-time>/` and keeps the images that run, for a possible rollback.
2. If the package on GitHub has anything new, shows it to you and brings it in (`./bin/git-update.sh`), then continues with the new version of the scripts.
3. Chooses the ECC version (see below, “The ECC line”): by default it stays in the current line; for a new line it asks you.
4. Pulls the new images while ECC is still running. If nothing changed, it stops here, without stopping ECC.
5. Shows you what changes (for example `ECC 1.2.59 → 1.2.71`) and offers a backup (default **YES**).
6. Makes the backup: ECC enters maintenance, the background services finish the work they have in progress, ECC is stopped, the volumes are archived and checked.
7. Starts the new version in maintenance: the database, its migration (`core-prepare`), then the services, and checks them.
8. Asks you whether to take ECC out of maintenance, then checks again: the API answers, also through the proxy, and no service restarts.

At the end it shows how long ECC took no requests, the duration of each step and the total (section [7.2](#72-what-you-see-while-a-command-runs)).

If a step fails after ECC was stopped, the script leaves ECC in maintenance, shows you what failed and offers to go back to the version from before: the old images, the old configuration and the data from the backup. While ECC was in maintenance after the backup, it took no request, so going back loses nothing.

> **Updating from an older package:** up to this version the messages were in Romanian; from now on they are in English by default. An update started in Romanian ends in Romanian and reminds you at the end; to keep Romanian: `sudo ./bin/lang.sh ro`.

#### The ECC line: v1.1, v1.2, ...

The version that ECC runs is the tag in `.env`, for example `CORE_VERSION=efiscal/md/sp:v1.1`. `v1.1` means the line 1.1: ECC gets its new versions (1.1.x). A tag such as `v1.1.296` pins a single version.

- `sudo ./bin/update.sh` shows the current line, the newest version in it and whether there is a new line.
- `sudo ./bin/update.sh apply` updates by default **only within the current line** (for example from 1.1.250 to 1.1.296). If there is a new line (for example 1.2), it asks you whether to move to it; the default answer is **NO**. With `--yes` the line never changes.
- To move directly to a new line: `sudo ./bin/update.sh apply --to v1.2`.
- Moving to a new line migrates the database; going back is possible only from a backup. The script makes the backup beforehand, and on an error it offers to go back, with the line from before in `.env`.

| Action                                                        | Command                                   |
| ------------------------------------------------------------- | ----------------------------------------- |
| Check: the current version and the newest available           | `sudo ./bin/update.sh`                    |
| Update with backup, maintenance, checks and rollback          | `sudo ./bin/update.sh apply`              |
| Update without questions (the default answers)                | `sudo ./bin/update.sh apply --yes`        |
| Move to the new line, for example 1.2                         | `sudo ./bin/update.sh apply --to v1.2`    |
| Go back to the state before the last update                   | `sudo ./bin/update.sh rollback`           |
| Put ECC into maintenance / take it out of maintenance         | `sudo ./bin/update.sh maintenance on` / `off` |
| The maintenance state                                         | `sudo ./bin/update.sh maintenance status` |
| The last operations (backup, restore, update)                 | `./bin/update.sh history`                 |
| Help and all the options                                      | `./bin/update.sh help`                    |

A few things worth knowing:

- With `rollback`, the data from the backup is restored only if you answer **YES**. After a successful update, ECC has taken new requests in the meantime, which the restore would lose, so the default answer is **NO**.
- For rollback, the images of the last 3 updates are kept. Backups are never deleted automatically.
- `./bin/git-update.sh` updates only this package (the scripts, `docker-compose.yml`, `.env`, `docker/`) and keeps the changes made locally. The keys in `.env` that you changed stay yours; if the same key or the same lines were also changed on GitHub, it asks you. `./bin/git-update.sh --check` only shows what is new.
- Each operation is recorded in `.ecc-update/history.log` (in English).

### 12. More information

For more details, read the **official installation and operation manual**: [docs/ECC-SP-v1.2-Manual-EN.pdf](docs/ECC-SP-v1.2-Manual-EN.pdf). Its newest edition comes with this package, through `git pull` or `./bin/git-update.sh`; its date is on the cover.

## Network and ports (security)

- ECC is reached on port **8443** (HTTPS) of the server: on the server itself at https://127.0.0.1:8443, and from the cash registers (POS) on the network at `https://<server address>:8443`.
- So that the cash registers can reach it, `docker-compose.yml` publishes the proxy on **every address of the server** (`"8443:443"`), on purpose. ECC publishes no other port.
- Docker writes its own firewall rules for a published port, so `ufw` and `firewalld` on the server **do not close it**. Keep port 8443 reachable only from the network of the cash registers:
  - never forward port 8443 from the internet to this server (on the router);
  - on a server with several networks (a public address, a VPN), publish the port only on its address in the cash registers' network, for example `"192.168.1.10:8443:443"` in `docker-compose.yml`, then run `sudo ./bin/restart.sh`; `./bin/git-update.sh` keeps this local change at the next updates;
  - a firewall in front of the server (the router) can allow port 8443 only from that network.

## Several ECCs on one server

Each script of this package acts on the ECC of its own folder. Docker, however, tells ECCs apart by their **name** (the compose project), not by their folder, and every copy of this package is named `ecc-sp`. Two folders left as they come are therefore **one ECC** for docker: the same containers, the same data (the volumes `ecc-sp_db` and `ecc-sp_app`) and the same port 8443. Starting ECC from the second folder takes over the containers of the first one, with the configuration of the second, on the same data.

A second ECC on the same server needs its own resources (the [System Requirements](#system-requirements), for each ECC) and, **before its first start**, in its own folder:

1. **Its own name.** Clone the package into another folder and add the name to its `.env`:

   ```sh
   git clone --depth 1 -b v1.2 https://github.com/efiscal/ecc-ps-acps.git ecc-sp-2
   cd ecc-sp-2
   echo 'COMPOSE_PROJECT_NAME=ecc-sp-2' >> .env
   docker compose config --format json | jq -r .name    # must print: ecc-sp-2
   ```

   The name may hold lowercase letters, digits, `-` and `_`. The scripts, ECC Manager and `diag.sh` take it from there: the containers of this ECC are `ecc-sp-2-…`, its volumes `ecc-sp-2_db` and `ecc-sp-2_app`, and its backups hold only this ECC. `./bin/git-update.sh` merges `.env` key by key, so the line stays at every update.
2. **Its own port.** In its `docker-compose.yml`, the proxy's line `- "8443:443"` becomes, for example, `- "8444:443"`. Its cash registers then use `https://<server address>:8444`, and the advice of the section above applies to this port too. `./bin/git-update.sh` keeps this change; if a new version changes the same line, it asks you.

Then start it with `./bin/start.sh` and install its licence (section [8](#8-install-the-licence)) at https://127.0.0.1:8444.

- `sudo ./bin/manager.sh` says at the top, and in the confirmation of each command, when the containers of its ECC were started from another folder: the two folders are then one ECC for docker.
- `sudo ./bin/diag.sh` checks the ECC of its folder; `sudo ./bin/diag.sh -p ecc-sp-2` checks another one, by its name.
- `docker compose ls` lists the ECCs that run on the server, each with its folder.
- Do not rename an ECC that already holds data: under a new name, docker creates new, empty volumes, and the data stays in the volumes of the old name. The ECC that already runs keeps `ecc-sp`; the new one gets the new name.
