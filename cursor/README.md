# Cursor - Coralogix ROI hooks

## Setup

For Coralogix AI Center Code Agents ROI: it links each Cursor conversation, and its cost, to the git branches, pull requests and tickets it worked on. Nothing to install on developer machines: no Python, no packages.

A single script, `hooks/cursor-roi.sh` (macOS/Linux) or `hooks/cursor-roi.ps1` (Windows), handles four Cursor hook events. Each event sends one OTLP/JSON span to `<endpoint>/v1/traces`, and AI Center uses it to link each Cursor conversation to the git branches it works on:

| Cursor event | Span | Repository and branch of |
|---|---|---|
| `sessionStart` | `agent_hook.SessionStart` | the project root |
| `beforeSubmitPrompt` | `agent_hook.UserPromptSubmit` | the project root |
| `afterFileEdit` | `agent_hook.PostToolUse` (`tool_name=Edit`) | the edited file's folder |
| `sessionEnd` | `agent_hook.SessionEnd` | the project root |

The span holds the conversation id, the user email, the origin URL (credentials stripped), `owner/repo`, and the current branch. It never holds prompt text, code, or file paths. The script needs only `git`, `curl` and the standard `sh` tools (built-in PowerShell 5.1 on Windows), always prints `{}` and exits 0, and runs git and the POST in the background, so it never blocks the agent. Without git, or outside a repository, the span is sent without the repository fields.

You need your Coralogix OTLP endpoint (for example `https://ingress.eu2.coralogix.com:443`, see the [region table](#otlp-ingress-by-region)) and a Send-Your-Data API key. Use one delivery path per machine, the dashboard or MDM. Both together send duplicate spans.

### Cursor Enterprise: team hooks in the dashboard

1. Copy the body of [`hooks/cursor-roi.sh`](hooks/cursor-roi.sh) and set the two values at the top: `CX_ENDPOINT="https://ingress.<region>.coralogix.com:443"` and `CX_API_KEY="<send-your-data-key>"`. Optionally set `CX_APPLICATION_NAME` and `CX_SUBSYSTEM_NAME`. Do the same with [`hooks/cursor-roi.ps1`](hooks/cursor-roi.ps1) (`$CX_ENDPOINT = '...'`, `$CX_API_KEY = '...'`) if you have Windows users.
2. In the Cursor dashboard, open **Rules, Commands, Hooks > Hooks**.
3. Add one hook entry per event and operating system, pasting the filled script body each time:

   | Event | macOS and Linux | Windows |
   |---|---|---|
   | `sessionStart` | `cursor-roi.sh` body | `cursor-roi.ps1` body |
   | `beforeSubmitPrompt` | `cursor-roi.sh` body | `cursor-roi.ps1` body |
   | `afterFileEdit` | `cursor-roi.sh` body | `cursor-roi.ps1` body |
   | `sessionEnd` | `cursor-roi.sh` body | `cursor-roi.ps1` body |

4. Save. Cursor syncs the scripts to each member's machine (`~/.cursor/managed/team_<id>/hooks/`) and runs them on the next event.

### Cursor Teams: system hooks through MDM

Teams-plan admins install a machine-wide `hooks.json` and the script with their MDM, running as root or SYSTEM. The deploy scripts bake the endpoint and key into the installed hook:

| OS | Script | Installs |
|---|---|---|
| macOS | `deploy-mdm.sh` | `/Library/Application Support/Cursor/hooks.json` and `hooks/cursor-roi.sh` |
| Linux | `deploy-mdm.sh` | `/etc/cursor/hooks.json` and `hooks/cursor-roi.sh` |
| Windows | `deploy-mdm.ps1` | `C:\ProgramData\Cursor\hooks.json` and `hooks\cursor-roi.ps1` |

macOS and Linux:

```bash
sudo ./deploy-mdm.sh --endpoint https://ingress.<region>.coralogix.com:443 --api-key <key>
# or: sudo CX_ENDPOINT=... CX_API_KEY=... ./deploy-mdm.sh
```

In Jamf, upload `deploy-mdm.sh` as a script and set parameter 4 to `--endpoint=https://ingress.<region>.coralogix.com:443` and parameter 5 to `--api-key=<key>`. `deploy-mdm.sh` does not edit an existing `hooks.json` that it did not write, because merging JSON safely needs jq or Python. In that case it still installs the hook, prints the four entries to add (`{ "command": "./hooks/cursor-roi.sh" }` under `sessionStart`, `beforeSubmitPrompt`, `afterFileEdit` and `sessionEnd`, as in [`hooks/hooks.example.json`](hooks/hooks.example.json)), and exits 1. Once the entries are in place, re-runs succeed.

Windows (Intune, SCCM, or any tool that runs PowerShell as SYSTEM):

```powershell
powershell -ExecutionPolicy Bypass -File deploy-mdm.ps1 -Endpoint https://ingress.<region>.coralogix.com:443 -ApiKey <key>
```

`deploy-mdm.ps1` merges into an existing `hooks.json`: it keeps every other entry, replaces an earlier `cursor-roi.ps1` entry, and saves the previous file as `hooks.json.bak`.

Both deploy scripts take optional `--application`/`--subsystem` (`-Application`/`-Subsystem`) and `--target-dir` (`-TargetDir`), and are safe to re-run on every check-in. The installed hook holds the Send-Your-Data key and is readable by every user of the machine, because Cursor runs it as the signed-in user.

Use a key that can only send data, and rotate it as you do your other ingestion keys. `deploy-mdm.ps1` lets only SYSTEM and Administrators change `C:\ProgramData\Cursor`. It stops if a standard user owns the existing `hooks.json`, so that an administrator can check that file first.

### Where the data goes

Coralogix stores these spans in the `ai.raw.anysphere.cursor.spans` dataset. The dataset is restricted by default: no one can read it until an admin [grants access](https://coralogix.com/docs/user-guides/data-layer/default-dataspace/ai-raw-anysphere-cursor-spans/).

### Uninstall

- **Dashboard:** delete the hook entries. Cursor removes the scripts at the next sync.
- **MDM:** delete `hooks/cursor-roi.sh` (or `hooks\cursor-roi.ps1`) and remove its four entries from `hooks.json` in the folder above. If the file has no other entries, delete it.

### Moving from the earlier Python hooks

Remove the earlier hooks from each machine, or both will run: delete the `coralogix_hook.*` files from `~/.cursor/hooks/`, and remove the entries that run them from `~/.cursor/hooks.json`. Uninstall the Coralogix extension if you installed the hooks with it.

## OTLP ingress by region

The scripts and the installers require `https://` (or `http://localhost`, `http://127.0.0.1`, or `http://[::1]` for a local collector). They reject any other scheme, so your API key is never sent in cleartext.

| Domain | OTLP endpoint |
|---|---|
| `us1.coralogix.com` | `https://ingress.us1.coralogix.com` |
| `us2.coralogix.com` | `https://ingress.us2.coralogix.com` |
| `eu1.coralogix.com` | `https://ingress.eu1.coralogix.com` |
| `eu2.coralogix.com` | `https://ingress.eu2.coralogix.com` |
| `ap1.coralogix.com` | `https://ingress.ap1.coralogix.com` |
| `ap2.coralogix.com` | `https://ingress.ap2.coralogix.com` |
| `ap3.coralogix.com` | `https://ingress.ap3.coralogix.com` |
