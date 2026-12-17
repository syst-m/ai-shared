# Sonos + Raspberry Pi — A Foolproof Guide

**Who this is for:** Anyone with Sonos speakers who wants a small, always-on computer (a Raspberry Pi) to act as the "brain" of their music — controlling the speakers, organizing a music library, and adding features the Sonos app doesn't offer. Written to be followed step-by-step, with every claim linked to its source.

**What you'll end up with:** A Pi sitting on the shelf that runs a music server, streaming your music to your Sonos speakers — controllable from any phone, tablet, or computer.

**Contents:** 1. Which project fits your goal · 2. Recommended path: Music Assistant (steps 1–6) · 3. Home Assistant · 4. Roon · 5. Scripting control · 6. Niche projects · 7. Pitfalls & fixes · 8. Citations

---

## 1. First, the honest answer

"Sonos server on a Raspberry Pi" can mean three different things. Pick the one that matches your goal before buying anything:

| Goal | What to run on the Pi | Cost | Best for |
|---|---|---|---|
| **Stream your own music library to the Sonos speakers, with one clean app** | **Music Assistant** (recommended) | Free | Most people. This is what most "Sonos server" projects actually build. |
| **Control Sonos from scripts, dashboards, or a smart home** | **SoCo** (Python) or **node-sonos-http-api** | Free | Automation fans; the building blocks other apps use |
| **A polished commercial music player running on the Pi** | **Roon Server** | ~$15/mo or ~$830 lifetime | Audiophiles who want the premium experience |

There is no way to replace Sonos's own *firmware* with open software — the speakers still run Sonos software. What the Pi adds is the **server/controller layer**: the library, the queue, and the smarts. ([SoCo](https://github.com/SoCo/SoCo) describes itself exactly this way: "a Python library for programmatic control of Sonos systems" — 1,600+ stars, still actively maintained as of December 2026.)

**One critical setting to know up front:** Sonos hides its control protocol behind a switch. **UPnP** (Universal Plug and Play) is the "let devices find each other" setting on your network. In the Sonos app, go to **Account → Privacy and Security → UPnP** and turn it **on** (the exact menu path shifts between app versions — if you don't see it, use the app's settings search for "UPnP"). Nearly every third-party tool depends on it: Home Assistant's [Sonos integration](https://www.home-assistant.io/integrations/sonos/) explicitly requires it, and it's the whole basis of SoCo's API.

---

## 2. The recommended path: Music Assistant on a Raspberry Pi

[Music Assistant](https://www.music-assistant.io/) (MA) is a free, open-source music server backed by the [Open Home Foundation](https://www.openhomefoundation.org/) — the same non-profit behind Home Assistant. It unites your files and streaming services (Spotify, Tidal, Apple Music, radio, podcasts) into one library and plays them through **speakers you already own**, with [official Sonos support](https://www.music-assistant.io/player-support/sonos/). The queue lives on the server, so closing the app never stops the music.

**Why this is the foolproof choice:** it's free, actively developed ([3,400+ GitHub stars](https://github.com/music-assistant/server); current release v2.11.0, Dec 16 2026 — following the v2.10.16 critical security release), and its docs describe a Raspberry Pi as exactly the kind of always-on device to run it on.

### What you need (about $60–90 total)

- **Raspberry Pi 3B+, 4, or 5** (any model from ~2016 on works; a Pi 4 with 2 GB is plenty — MA is a lightweight app)
- **microSD card, 32 GB+** (name brand: SanDisk/Samsung)
- **Official power supply** (the #1 cause of flaky Pi projects is a phone charger that can't deliver steady power)
- **Network:** Ethernet strongly preferred over Wi-Fi for a server. If Wi-Fi is the only option, that's fine for music.

### Step 1 — Install the operating system (20 minutes)

1. On your computer, download [Raspberry Pi Imager](https://www.raspberrypi.com/software/) (free, official).
2. Insert the microSD card, open Imager, select your Pi model, choose **"Raspberry Pi OS (64-bit)"**, and click Write.
3. Current Imager prompts for a hostname, username, and password right after you pick the OS (older versions use the gear icon for this). Set a hostname (e.g. `musicserver`), enable **SSH**, and set a username/password you'll remember. Write the password on paper. (If you skip the username, Raspberry Pi OS's default user is `pi`.)
4. When it finishes, put the card in the Pi, connect power (and Ethernet if you have it), and wait ~1 minute for it to boot.

### Step 2 — Log in (5 minutes)

A **terminal** is the window where you type commands to a computer — on a Mac it's the built-in app called **Terminal**; on Windows, use [Windows Terminal](https://apps.microsoft.com/detail/9N0DX20HK701) or [PuTTY](https://www.putty.org/) (both free). **SSH** is simply a way to type commands *to another computer* over your network.

In your terminal, type:

```
ssh yourusername@musicserver.local
```

Type the password you set. You're now typing commands *to the Pi*. The `.local` address works via **mDNS**, a local address book that modern systems support (Windows 10+, macOS; on Linux it's provided by Avahi, which Raspberry Pi OS includes).

### Step 3 — Install Docker (5 minutes)

Docker is the standard way to package and run server apps — think "an app-store format that works on any Linux." Docker runs apps as **containers** (self-contained app packages); the **image** is the downloadable file a container is built from. One command installs Docker:

```
curl -fsSL https://get.docker.com | sudo sh
```

This pipes Docker's official install script ([docs](https://docs.docker.com/engine/install/)) into your shell as administrator (`sudo`) — it runs as-is; the link lets you inspect it first.

**Important:** this adds your user to the `docker` group, but group changes only take effect at the next login. Type `exit`, log back in with the `ssh` command above, *then* continue — otherwise every `docker` command will say `permission denied`. (Alternatively, prefix docker commands with `sudo`.)

### Step 4 — Run Music Assistant (5 minutes)

```
docker run -d \
  --name music_assistant \
  --restart unless-stopped \
  --network host \
  -v ~/music_assistant:/data \
  -v ~/Music:/data/music_1 \
  ghcr.io/music-assistant/server:latest
```

What this does, line by line:
- `-d` — run in the background
- `--restart unless-stopped` — **starts automatically every time the Pi reboots** (this is the whole "server" feeling)
- `--network host` — lets MA see every speaker on your network (required for finding Sonos players)
- `-v ~/music_assistant:/data` — puts MA's database where you own it (the official docs' required data location; makes backup trivial)
- `-v ~/Music:/data/music_1` — the folder where your music files live (MA's default music-folder convention)
- `ghcr.io/music-assistant/server:latest` — the official image from [MA's container registry](https://github.com/music-assistant/server/pkgs/container/server)

### Step 5 — Set it up in the browser (15 minutes)

1. Open `http://musicserver.local:8095` in any browser (port 8095 is MA's built-in web page).
2. Add a **player provider**: choose **Sonos**, and MA will list the Sonos speakers on your network. (Remember the UPnP switch from Section 1 — this is where it matters.)
3. Add a **music provider**: start with **Local files** — enter `/data/music_1` as the path (that's how the container sees your `~/Music` folder from Step 4). Then optionally connect Spotify/Tidal/etc. — each service keeps its own login.
4. Pick a speaker and press play. The queue now lives on the Pi. **You control playback from Music Assistant's app or web page from now on; the Sonos app keeps working for its own features (room setup, Trueplay, alarms).**

**Getting your music into `~/Music`:** from a terminal, copy files directly — `scp song.mp3 yourusername@musicserver.local:~/Music/` — or, for drag-and-drop from Windows, install Samba (`sudo apt install samba` and share `~/Music`). Start with a few albums; you can bulk-copy later.

### Step 6 — Prove it survives a reboot (2 minutes)

```
sudo reboot
```

Wait a minute, reopen `http://musicserver.local:8095`. If it's back — you have a real server. Everything above is covered in [MA's installation docs](https://www.music-assistant.io/installation/), which also cover the Home Assistant add-on route if you already run Home Assistant.

### Updating Music Assistant later

```
docker pull ghcr.io/music-assistant/server:latest
docker stop music_assistant && docker rm music_assistant
# then re-run the docker run command from Step 4
```

Every few months, also refresh the Pi's own software: `sudo apt update && sudo apt upgrade`.

---

## 3. Alternative A — Home Assistant on the Pi

If you want the Pi to run the **whole smart home** (lights, sensors, *and* Sonos), install [Home Assistant](https://www.home-assistant.io/) instead — it runs on Raspberry Pi as its own complete OS image (no Docker needed; you flash it like Raspberry Pi OS). Its built-in [Sonos integration](https://www.home-assistant.io/integrations/sonos/) controls volume, grouping, and now-playing, and works with IKEA Symfonisk too. Home Assistant can then play music through Sonos via its [Media Player](https://www.home-assistant.io/getting-started/concepts-terminology/#media-players) system — and [Music Assistant](https://www.music-assistant.io/integration/installation/) plugs into it as the music brain.

**Choose this if:** smart-home control matters as much as music. **Choose plain MA if:** music is the goal.

## 4. Alternative B — Roon Server on the Pi

[Roon](https://roon.app/) is the premium commercial option: a music server + gorgeous browser + streaming, and Sonos speakers appear in Roon as high-quality outputs via **RAAT** (Roon's own high-quality streaming protocol). Roon runs on Raspberry Pi 3/4/5 (see [Roon's download page](https://roon.app/downloads)), though a Pi 4 or 5 is recommended for comfortable use. It costs real money (~$15/month or ~$830 lifetime — see [roon.app/pricing](https://roon.app/pricing)).

**Choose this if:** you're an audiophile who'd pay for polish. **Otherwise:** MA does 90% of it free.

## 5. Alternative C — Scripting control with SoCo / node-sonos-http-api

For the programmer in the family:

- **[SoCo](https://github.com/SoCo/SoCo)** (Python, [docs](https://soco.readthedocs.io/en/stable/)) — three lines to list every speaker on your network:
  ```python
  from soco import discover
  for speaker in discover():
      print(speaker.player_name)
  ```
  Then `speaker.volume = 15`, `speaker.play()`, group rooms, read what's playing — everything the Sonos app does.
- **[node-sonos-http-api](https://github.com/jishi/node-sonos-http-api)** (Node.js, 1,900+ stars) — wraps Sonos in simple web URLs like `/play/living%20room`, perfect for buttons, dashboards, and home automation.

These pair beautifully with Music Assistant (use MA for the library, SoCo for custom tricks).

## 6. Fun niche projects (proof this ecosystem is alive)

- **[Vinylemulator](https://github.com/hankhank10/vinylemulator)** (180+ stars) — recreates the tactile experience of browsing your vinyl collection on your Sonos system, with album art, backed by Spotify.
- **[USB Turntables to Sonos with RPi](https://github.com/basdp/USB-Turntables-to-Sonos-with-RPi)** (130+ stars) — plugs a USB turntable into the Pi and streams the vinyl *through* the Sonos speakers.
- **[AirConnect](https://github.com/pwt/docker-airconnect-arm)** — adds AirPlay to Sonos, so any iPhone/Mac can stream to them via Docker on the Pi.
- **[sonos-pi-controller](https://github.com/Villarrealized/sonos-pi-controller)** — turns the Pi + a touchscreen into a wall-mounted Sonos remote.

---

## 7. Pitfalls & fixes (the "foolproof" part)

| Symptom | Cause | Fix |
|---|---|---|
| App can't find the speakers | UPnP switched off in the Sonos app | Sonos app → search settings for "UPnP" → enable it ([HA docs](https://www.home-assistant.io/integrations/sonos/)) |
| Speakers on Wi-Fi, Pi on Ethernet (or vice versa) — no discovery | Router "AP/client isolation" or VLANs block device discovery | Put the Pi and speakers on the same network segment; disable AP isolation |
| Pi randomly freezes/corrupts | Undervoltage from a weak power supply | Use the official PSU; check `vcgencmd get_throttled` (should print `throttled=0x0`) |
| MA works now, gone after reboot | Ran without `--restart unless-stopped` | Re-run the docker command with that flag (Step 4) |
| `docker` says `permission denied` | Group membership needs a re-login | `exit`, ssh back in (Step 3) |
| Something's wrong and you don't know what | — | `docker logs music_assistant` — the standard first look at any Docker app |
| Old Sonos speaker not supported by modern apps | Speaker is on **S1** (the older software generation, no longer receiving new features) while apps target **S2** | Check [Sonos' support site](https://support.sonos.com/en-us/) for your model's generation; SoCo supports both generations; Roon's RAAT needs S2 |
| Can't reach the Pi by name from some devices | mDNS (`*.local`) doesn't cross all routers/subnets | Reserve a fixed IP for the Pi in the router and use the IP instead of the hostname |

## 8. Citations

1. Music Assistant — https://www.music-assistant.io/ (official site; Sonos player support: https://www.music-assistant.io/player-support/sonos/; install docs: https://www.music-assistant.io/installation/)
2. Music Assistant server repo — https://github.com/music-assistant/server (v2.11.0, Dec 2026)
3. SoCo (Sonos Controller) — https://github.com/SoCo/SoCo · docs: https://soco.readthedocs.io/en/stable/
4. node-sonos-http-api — https://github.com/jishi/node-sonos-http-api
5. Home Assistant Sonos integration — https://www.home-assistant.io/integrations/sonos/ (UPnP requirement stated under Prerequisites)
6. Roon — https://roon.app/ (downloads: https://roon.app/downloads, pricing: https://roon.app/pricing)
7. Docker install on Linux — https://docs.docker.com/engine/install/
8. Raspberry Pi Imager — https://www.raspberrypi.com/software/
9. Sonos support (S1/S2 generations) — https://support.sonos.com/en-us/
10. Vinylemulator — https://github.com/hankhank10/vinylemulator · USB turntables: https://github.com/basdp/USB-Turntables-to-Sonos-with-RPi · AirConnect: https://github.com/pwt/docker-airconnect-arm · Touch controller: https://github.com/Villarrealized/sonos-pi-controller
11. Open Home Foundation — https://www.openhomefoundation.org/ · Windows Terminal — https://apps.microsoft.com/detail/9N0DX20HK701 · PuTTY — https://www.putty.org/

---

*All links verified December 16, 2026 (fact-checked by two independent reviews). Star counts and version numbers from GitHub on the same date.*
