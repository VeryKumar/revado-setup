# Revado Setup

The Windows installer that gets an office computer ready to run Revado around the clock: the local AI model
sized to its hardware, remote access for Revado support, the watchdog, and the settings that keep it awake and
signed in. Download: https://www.revado.ai/downloads (the latest release's `RevadoSetup.exe`).

## What it does

`RevadoSetup.exe` is an Inno Setup wizard around `scripts/Install-Revado.ps1`:

1. Shows what will be installed (`installer/WHAT-THIS-INSTALLS.txt`).
2. Reads the hardware (`scripts/Detect-Hardware.ps1`) and shows the local-model profile it picked.
3. Asks for a **setup code** (optional) and the optional parts: remote access, local model, watchdog, automatic
   sign-in.
4. Runs `Install-Revado.ps1 -Mode Apply -Only <steps>` in a visible window. Every step checks first and changes
   only what is missing, so running it again is safe.

| Step | What |
|---|---|
| preflight | Windows version, graphics, disk, BitLocker, pending restart; saves `config\hardware.json` |
| folders | `C:\ProgramData\Revado` (bin, config, capture), locked to SYSTEM, Administrators and the agent user |
| shell-history | clears saved PowerShell history (it can hold typed passwords) |
| power | never sleep or hibernate on AC; Fast Startup off |
| updates | Windows Update active hours 6:00-23:00 so restarts happen overnight |
| autologon | Sysinternals Autologon (signature checked) signs the agent user in after restarts |
| chrome | installs Google Chrome if missing |
| python | Python 3.12 for all users; creates `C:\ProgramData\Revado\agents\app` |
| tailscale | installs and joins Revado's tailnet (auth key from the setup code), unattended mode |
| rustdesk | installs as a service, direct IP access for Tailscale, optional own relay server, prints the RustDesk ID |
| ssh | OpenSSH Server, Revado's public keys only, no passwords, firewall limited to 100.64.0.0/10 |
| ollama | installs Ollama (signature checked) for the agent user and downloads the profile's model(s) |
| agekey | age key for this computer's encrypted credential file |
| watchdog | `\Revado\Watchdog` every 5 min as SYSTEM: restarts Tailscale/RustDesk/sshd/Ollama, checks disk and DB |
| practice | read only: `scripts/Discover-Practice.ps1` reads working days, hours, lunch and chairs from the practice software (Open Dental today; others detected only); saves `config\practice.json` + `config\openslots.suggested.json`, and sends them with the enrollment (`POST {EnrollUrl}/{CODE}/practice`) |
| antivirus | warns when a third-party antivirus (e.g. Norton 360) may block Revado's scripts |

## Local model profiles

`config/profiles.json`, first match wins. Change models there only.

| Profile | When | Model |
|---|---|---|
| gpu-large | NVIDIA/AMD card with 10 GB+ and 16 GB RAM | qwen3-vl:8b-instruct |
| gpu-small | card with 6-10 GB and 16 GB RAM | qwen3-vl:4b-instruct |
| cpu | no usable card, 16 GB RAM | qwen3-vl:2b-instruct |
| cloud-only | under 16 GB RAM | none (Revado's hosted models) |

## Settings: setup code, bundle, or defaults

No secret is ever inside the `.exe`. Settings come from, first found wins:

1. `-BundlePath client.json`: a file from Revado (may carry a `secrets` section).
2. `-SetupCode CODE`: `POST {EnrollUrl}/{CODE}` with `{"computer": "<name>"}` returns the same JSON.
   **The endpoint is not built yet** (`https://app.revado.ai/api/device-setup` is a placeholder): until it is,
   setup runs with defaults, and Tailscale/RustDesk/SSH keys are finished by Revado over RustDesk.
3. `client.json` + `bundle.secrets.json` next to the script (how the first towers were set up).
4. Defaults.

The JSON shape (all optional):

```json
{
  "client": "dental-wellness",
  "tower": { "hostname": "dw-tower", "agent_user": "bilal", "tailscale_tags": ["tag:revado-cell"],
             "ssh_public_keys": ["ssh-ed25519 AAAA... revado-mini"], "update_active_hours": {"start": 6, "end": 23} },
  "rustdesk": { "server": "rd.revado.ai", "key": "..." },
  "ollama": { "enabled": true, "models": ["qwen3-vl:8b-instruct"] },
  "opendental": { "db_host": "NT-FS1", "db_port": 3306 },
  "revado": { "url": "https://<slug>.revadorx.com", "clinic_id": 1 },
  "heartbeat_url": "https://...",
  "secrets": { "tailscale_auth_key": "tskey-auth-... (single use, tagged)", "rustdesk_password": "..." }
}
```

## Run by hand

```powershell
# as administrator
.\scripts\Install-Revado.ps1                       # plan only, changes nothing
.\scripts\Install-Revado.ps1 -Mode Ask             # plan, then asks
.\scripts\Install-Revado.ps1 -Mode Apply -Only power,watchdog
```

## Practice hours and open times

The `practice` step reads, from the last 180 days of appointments (counts only): the weekdays the office works (on
half its weeks or more), the hours (an hour is working when it has a quarter of that day's busiest hour), lunch (a
quiet hour between working hours), occasional days (e.g. some Fridays), each chair's top appointment types, and the
chair that holds most consults, cleanings and new-patient visits. It also says whether Open Dental's own Slots API can
answer (it needs provider schedules; blockout-only offices cannot) and whether holidays are entered.

Revado uses `practice.json` to set the clinic's hours, and `openslots.suggested.json` as the starting config for the
open-times job (project-revado `chart-agent/dentalagents/openslots.py` + `tower/open_slots.ps1`), which pushes the
chairs' open times to `/api/open-slots/sync/service` every 30 minutes so text replies offer only times still free.
The enrollment endpoint is not built yet; until it is, Revado reads `practice.json` over SSH.

## Build and release

CI (`.github/workflows/build.yml`, windows-latest) parses and lints every script, runs the hardware reading and a
Plan run on a clean machine, and builds `dist/RevadoSetup.exe` with Inno Setup. Push a tag `vX.Y.Z` to publish a
GitHub release with the `.exe` and its SHA-256; the website links to `releases/latest/download/RevadoSetup.exe`.

## Not done yet

- **Code signing.** Unsigned, Windows SmartScreen shows "Windows protected your PC" (More info > Run anyway), and
  some antivirus products quarantine it. Azure Trusted Signing (about $10/month) or an OV/EV certificate, then a
  signing step in CI.
- **Enrollment endpoint** in Revado for setup codes (single-use code → client JSON with a fresh tagged Tailscale
  auth key and the office's SSH keys).
- **Agent code deployment.** Setup prepares Python and the folder; Revado still copies the agents over SSH.
- **Norton 360 and similar** block writes to `C:\ProgramData\Revado\bin`; setup warns, and a person adds the
  exclusion.
