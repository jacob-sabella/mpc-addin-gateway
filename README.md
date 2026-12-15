# MPC Gateway

> [!WARNING]
> **This is not a Caddy project.** I'm not affiliated with the Caddy developers, and they have nothing to do with this
> addin. It was built with AI ([Claude Code](https://claude.ai/code)). If something goes wrong while you're using it,
> please **don't report it to Caddy**. Open an issue [here](https://github.com/jacob-sabella/mpc-addin-gateway/issues)
> instead.

MPC Gateway puts the web pages of your MPC's addins behind one HTTPS address and one password.

Addins such as MPC Remote, MPC Commander and MPC File Browser each run a small web server on the device. For safety they
only listen on the device itself, so without the gateway you need an SSH tunnel for each one. The gateway runs
[Caddy](https://caddyserver.com) beside MPC and serves them all. After you log in, a start page lists every addin that
has a web page and shows whether it's running. The addins still listen on the device only. The gateway is the only one
that faces the network, and every page it serves needs the password.

![The start page on an MPC Key 37: three addins running, a fourth declared but not running, and the default-password warning](docs/screenshots/landing.png)

It also:

- gives the MPC a name of your choice on the network, such as `https://studio-mpc.local`
- has a certificate page with install steps for iPhone, iPad, Mac, Windows, Android and Linux, so browsers stop warning
- makes a certificate authority that browsers only accept for local names and private addresses

It works on MPC OS standalone devices (MPC Live, One, X, Key and Force, and the MPC Sample), Gen1 and Gen2.

## Connecting

Log in as `mpc`, password `mpc`. Change the password on the Settings page (or with `password=` in the settings file)
before you open the gateway to a network. The start page shows a warning until you do.

By default the gateway also listens on the device only. One SSH tunnel reaches everything:

```sh
ssh -N -L 8443:127.0.0.1:443 root@<device address>
```

Then open `https://localhost:8443`.

To skip the tunnel, set `bind=0.0.0.0` in the settings (a first install asks you). Any computer or phone on the same
network can then open `https://<device address>` or `https://<device name>.local`. The start page shows the `.local`
address.

## The device's name

The MPC answers at its name with `.local` after it. Every unit of a model has the same stock name, such as
`mpc-live-iii`, so two of the same model on one network need different names.

To change it, fill in Device name on the Settings page, or set `hostname=` in the settings file. The new name works
within seconds of saving. You don't have to restart MPC or reinstall the certificate on your phones and computers. The
gateway also keeps answering at the stock name, for as long as your network still finds the MPC there.

The firmware puts the stock name back at every boot, and the gateway sets yours again when MPC starts. Empty the setting
to go back to the stock name.

## The certificate

The gateway uses HTTPS, so your password never crosses the network in the clear. The device makes its own certificate
authority without using the internet, and browsers don't know it, so they warn you the first time. You can click past
the warning, or install the certificate once on each phone or computer.

The certificate page, linked at the bottom of the start page, has the steps and opens the ones for the system you're on:

| System | What you do |
|---|---|
| iPhone, iPad | Install a profile, then turn the certificate on under Certificate Trust Settings |
| Mac | Paste a command into Terminal |
| Windows | Paste a command into PowerShell (no administrator needed) |
| Android | Download the certificate and install it in the Settings app. Chrome uses it; many other apps don't |
| Linux | Download the certificate and run a command |

Install it over a network you trust.

### What the certificate can do

Browsers accept it only for `.local` names, `localhost`, the device's own name and private network addresses. Someone
who copies the key from your MPC can't use it to impersonate other websites.

Each MPC's certificate authority has its own name, made of the device's name and four random characters (`MPC Gateway
studio-mpc 41ae`), so you can tell two MPCs apart in your phone's settings. It keeps that name if you rename the device.

To replace it, for example on an MPC that changed hands, use "Make a new certificate authority" at the bottom of the
certificate page. Then remove the old one from each phone and computer and install the new one.

### Upgrading from 1.0.2 or older

An upgrade keeps the certificate authority you have, because you may have installed it. That one is called "Caddy Local
Authority", and it could sign for any website. Replace it as described above to get one that's limited.

## The start page

The start page lists every addin that declares a web page in its `addin.manifest`. The dot is green while the addin's
server is running and red when it isn't (for example, when you switched the addin off with `enabled=0`). The list
updates within seconds when you install or remove an addin.

An addin that works under a path of the gateway opens there (`https://<device>/files/`). Any other opens on its own port
plus 10000, so MPC Remote on 6720 becomes `https://<device>:16720`. They all ask for the same password. If an addin
isn't running, its page says so and gives the start page's address.

The gateway lists only what addins declare. It doesn't look for other servers or send requests to ports to find them:
MPC's own internal ports look just like an addin's from outside, and a stray request could disturb MPC while you play.

## The settings page

The Settings link at the top of the start page opens a form for everything in the [settings](#settings) table. When you
save, the gateway restarts with the new settings within a few seconds, and the page opens the new address. Two settings
wait for MPC's next start: whether the gateway runs at all, and its CPU priority.

If you switch to device only from another computer, you lose access there except through an SSH tunnel. The page tells
you when that happens.

Saving rewrites the settings file in place and keeps its comments.

## For addin authors: declaring a web page

Add these lines to your addin's `addin.manifest` (the keys are in mpc-vst-plugins' docs/ADDINS.md):

```sh
ADDIN_WEB_PORT=6760           # your web server's port, on 127.0.0.1
ADDIN_WEB_PORT_SETTING=port   # optional: the key in your settings file (ADDIN_CONF) that changes that port
ADDIN_WEB_PATH=/files/        # optional: your pages work under this path (all links relative or under it)
```

`ADDIN_NAME` is the name on the start page. Without `ADDIN_WEB_PATH`, your server gets a port of its own and needs no
changes. The gateway uses `/settings/` and `/certificate/` itself, so an addin that asks for either gets a port instead.

Requests reach your server with `Host: 127.0.0.1:<port>`, as they would through an SSH tunnel, plus the usual
`X-Forwarded-For`, `X-Forwarded-Proto` and `X-Forwarded-Host` headers.

Every request also carries `X-MPC-Gateway-User`, the user who logged in to the gateway. The gateway replaces any value a
client sends, so your addin can skip its own login and use that one. Do this only while your server listens on
`127.0.0.1`, because anything that reaches it directly could send the header too. MPC File Browser does this when you
turn on `gateway_login=1` in its settings.

From your manifest, the gateway reads only those keys, `ADDIN_NAME` and `ADDIN_CONF`. It reads them as text and never
runs the file.

## Your own routes

For a server no addin declares, you can:

- set `forward=name:local_port:gateway_port`, which puts a port of the gateway, with the password, in front of a server
  on `127.0.0.1:local_port` and lists it on the start page
- add a file `routes.d/<name>.caddy` in the gateway's folder, with [Caddyfile](https://caddyserver.com/docs/caddyfile)
  directives that go inside the gateway's site, behind its password (for example
  `handle_path /mine/* { reverse_proxy 127.0.0.1:9000 }`). If Caddy refuses one, the gateway skips it and logs that; the
  rest keep working.

## Settings

The settings file is `/data/mpc-addins/gateway/mpc_gateway_addin.conf`. The gateway reads it each time MPC starts, and an
upgrade keeps your edits.

| Key | Default | What it does |
|---|---|---|
| `enabled` | `1` | `0` starts nothing |
| `bind` | `127.0.0.1` | `127.0.0.1`: the device only, through a tunnel. `0.0.0.0`: every network the device is on |
| `port` | `443` | the HTTPS port (MPC's own web server has 80) |
| `hostname` | empty | the device's name; it answers at `<hostname>.local`. Lower-case letters, digits and inner hyphens, up to 63. Empty: the stock name |
| `user` | empty | the user name. Empty: `mpc` |
| `password` | empty | the password, no spaces, quotes or backslashes. Empty: `mpc` |
| `forward` | empty | your own ports, `name:local_port:gateway_port`, separated by spaces |
| `nice` | `19` | Caddy's CPU priority, 0 to 19 (higher is gentler). It also runs in the idle disk class, on one CPU core |
| `memory_mb` | `64` | a soft memory limit (Go's `GOMEMLIMIT`) |
| `rescan_s` | `10` | how often, in seconds, it looks again at the addins and at the device's name and network addresses (a new Wi-Fi network gets a certificate within that time) |
| `log` | empty | a file to append Caddy's and the script's log to |
| `config` | empty | a Caddyfile of your own, used instead of the one made from these settings and the addins |
| `addins_dir` | empty | the folder that holds every addin's folder (empty: `/data/mpc-addins`) |

The same folder holds `password.hash` (what Caddy is given), the `Caddyfile` written at each start, the pages in `www/`,
the certificate authority in `ca/` (in `data/` if 1.0.2 or older made it) and Caddy's certificates in `data/`.
Uninstalling leaves the folder and those files in place. If you delete it, a new install makes a new certificate
authority.

## Security notes

- One password protects every page, with HTTP basic authentication over HTTPS. Anyone who has it can do whatever each
  addin allows (see the table in mpc-vst-plugins' docs/ADDINS.md, "Addins that listen on the network") and change the
  gateway's settings.
- The default password, `mpc`, is the same on every device. The gateway listens on the device only until you open it, so
  change the password first.
- The device uses `openssl` to make the certificate authority. Its root signs one intermediate certificate, which X.509
  name constraints limit to local names and private addresses. The root's key exists only in `/tmp`, which is in memory
  on the devices, and is deleted straight after. The MPC keeps only the intermediate's key.
- A device address outside the private ranges gets a certificate from a separate authority that nobody installs, so
  browsers warn there.
- If the device has no `openssl`, Caddy makes an authority that isn't limited, and the certificate page says so.
- The settings page's backend, `gateway-settings`, is a small program of this repo. It listens on a socket in the
  gateway's folder, and Caddy passes requests to it only after the login. It writes the settings file and the marker
  files that ask for a restart or a new certificate authority, and checks every value. It refuses a change that doesn't
  carry the page's own request header, so a page on another site can't change the settings through a browser that's
  logged in.
- Caddy has no limit on login attempts, so use a long password. Each wrong one costs Caddy a bcrypt hash (cost 10), but it
  runs on one core at the lowest priority, so guessing can't take MPC's CPU away.
- Caddy runs as root, as everything on the device does.

## Installing

Get it from the [MPC plugin catalog](https://open-mpc.github.io/), or download a zip from this repo's Releases page:

- `-mpc-armv7.zip` for Gen1: MPC Live and Live II, One, X, Key 61 and Key 37, Force
- `-mpc-aarch64.zip` for Gen2: Live III, One G2, Key G2, and the MPC Sample

Unzip it and follow its `INSTALL.md`: copy the folder to the device over SSH and run `install.sh` there. You need root
shell access, and the install restarts MPC, so save your project first.

To uninstall, run `sh /data/mpc-addins/gateway/uninstall.sh`. A name you set stays until the next reboot.

`tested.json` lists the devices each version was tested on.

## How it works

MPC Gateway is an addin: a small shared library that MPC loads as it starts, through `LD_PRELOAD`. All the library does
is launch `gateway-run.sh` from its folder as a separate process. The script:

- sets the device's name and, at the first start, makes the certificate authority
- writes Caddy's config from the settings and the addins' manifests
- runs Caddy (its own static binary, in the same folder) and the settings page's backend
- keeps the start page current, and reloads Caddy when an addin comes or goes or the device's name or addresses change
- restarts everything after a save on the settings page, and Caddy if it exits
- stops it all when MPC exits

### Why the library starts a program

The catalog flags the library for calling `fork` and `execve`, which is how it starts the script. It uses a double fork,
so MPC never has to wait for the script or reap it. Everything is prepared before the first fork, and only plain system
calls run between fork and exec.

The script runs in its own session, without `LD_PRELOAD` (so Caddy doesn't load the addins), with every signal at its
default, at the `nice` value and in the idle disk class. The library does nothing in a process whose executable isn't
named `MPC` or `MPC Sample`.

## How it's built

This repo contains none of Caddy's code or binaries. `upstream.env` names the release and the SHA-256 of its files, and
the build downloads them and refuses anything that doesn't match.

```sh
./build.sh            # Gen1: build/
./build.sh aarch64    # Gen2: build/aarch64/
tests/test.sh         # host tests: the library and the script (sh, and BusyBox)
tests/smoke.sh armv7  # the real Caddy run by the script under QEMU, with stand-in addins (and: aarch64)
```

`build.sh` compiles the library and `gateway-settings` (static) in Docker, with QEMU for the target CPU. The Gen1 library
is built against glibc 2.31, so it loads on older MPC OS. The script then runs `tools/fetch-upstream.sh`, which downloads
Caddy's release tarball and licence and checks them against `upstream.env`.

Releases come from CI. Run the Release workflow with a version, and it attaches both zips to a draft release. Install
that zip on a device, then publish the draft (as a prerelease while the version is 0.x).

### Updating Caddy

The Upstream workflow runs daily. When Caddy has a newer stable release, the workflow checks the tarballs against Caddy's
own checksum list, moves `upstream.env` to it, builds and tests both packages with it, and opens a pull request that
links the test run. Read Caddy's release notes, merge, and run Release with a new version. To move to a specific tag, run
Upstream by hand with that tag, or locally: `tools/upstream-check.sh <tag>`.

## Vibe coded

This project was built with [Claude Code](https://claude.ai/code): the addin library, the launch script, the settings
handling, the web pages and their backend, the tests and the build tooling.

## Credits and license

Caddy is by Matthew Holt and the Caddy authors, under Apache-2.0. Its licence ships in every zip as `LICENSE-caddy`, and
the binary is the unmodified upstream release. This repo only packages it for the MPC.

This repo is MIT.
