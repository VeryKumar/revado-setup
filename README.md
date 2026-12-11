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
2. `-SetupCode CODE`: a one-time code a Revado admin makes on the office's Revado (Admin > Device setup). It starts
   with the office's Revado name, e.g. `dentalwellness-7K3M-Q9TX-B2HD`, which fills `{tenant}` in `-EnrollUrl`
   (default `https://{tenant}.revadorx.com/api/device-setup`). Setup POSTs
   `{"code", "hostname", "hardware": <Detect-Hardware.ps1 reading>, "preview"}` there and gets the JSON below.
   The first Apply/Ask run uses the code up; Plan mode sends `preview: true`, which checks the code and returns the
   settings without secrets and without using it. Codes expire (1 day by default) and can be stopped on the page.
3. `client.json` + `bundle.secrets.json` next to the script (how the first towers were set up).
4. The settings an earlier run saved in `C:\ProgramData\Revado\config\client.json`, so running setup again needs no
   new code (a used code is refused, and setup falls through to these).
5. Defaults.

The JSON shape (all optional):

```json
{
  "client": "dental-wellness",
  "tower": { "hostname": "dw-tower", "agent_user": "bilal", "tailscale_tags": ["tag:revado-cell"],
             "ssh_public_keys": ["ssh-ed25519 AAAA... revado-mini"], "update_active_hours": {"start": 6, "end": 23} },
  "rustdesk": { "server": "rd.revado.ai", "key": "..." },
  "ollama": { "enabled": true, "models": ["qwen3-vl:8b-instruct"] },
  "opendental": { "db_host": "NT-FS1", "db_port": 3306 },
  "heartbeat_url": "https://hc-ping.com/...",
  "model_profile": "gpu-small",
  "revado": { "url": "https://dentalwellness.revadorx.com", "clinic_id": 1, "device_id": 7,
              "heartbeat_url": "https://dentalwellness.revadorx.com/api/device-setup/heartbeat" },
  "secrets": { "device_token": "rvd_dev_...", "tailscale_auth_key": "tskey-auth-... (single use, tagged)",
               "rustdesk_password": "..." }
}
```

`rustdesk` may also carry `relay`. `model_profile` (set per code) overrides the hardware's pick; `-ModelProfile`
overrides both.

Secrets are used in memory and never written, with one exception: `device_token`, this computer's own token. It is
saved in `C:\ProgramData\Revado\config\device.token`, encrypted for this machine with Windows DPAPI and readable only
by SYSTEM and Administrators. The watchdog sends its status with it to `revado.heartbeat_url` (check names and
numbers, no patient data), and Revado's Device setup page shows when each computer last reported. Revoking the
computer there makes the token useless. It is not a tenant-wide credential. A Tailscale key or RustDesk password
attached to a code is handed over once and cleared from Revado when the code is used, stopped or expires.

## Run by hand

```powershell
# as administrator
.\scripts\Install-Revado.ps1                       # plan only, changes nothing
.\scripts\Install-Revado.ps1 -Mode Ask             # plan, then asks
.\scripts\Install-Revado.ps1 -Mode Apply -Only power,watchdog
```

## Build and release

CI (`.github/workflows/build.yml`, windows-latest) parses and lints every script, runs the hardware reading and a
Plan run on a clean machine, runs a Plan with a setup code against a stand-in enrollment server
(`tests/enroll-response.json`), and builds `dist/RevadoSetup.exe` with Inno Setup. Push a tag `vX.Y.Z` to publish a
GitHub release with the `.exe` and its SHA-256; the website links to `releases/latest/download/RevadoSetup.exe`.

## Not done yet

- **Code signing.** Unsigned, Windows SmartScreen shows "Windows protected your PC" (More info > Run anyway), and
  some antivirus products quarantine it. Azure Trusted Signing (about $10/month) or an OV/EV certificate, then a
  signing step in CI.
- **Tailscale keys made by Revado.** An admin pastes a single-use tagged auth key into the code today; Revado could
  mint one per code with a Tailscale API key.
- **Agent code deployment.** Setup prepares Python and the folder; Revado still copies the agents over SSH.
- **Norton 360 and similar** block writes to `C:\ProgramData\Revado\bin`; setup warns, and a person adds the
  exclusion.
