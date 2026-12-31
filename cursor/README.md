# Cursor - Coralogix ROI hooks

## Setup

For Coralogix AI Center Code Agents ROI: it links each Cursor conversation, and its cost, to the git branches, pull requests and tickets it worked on. Nothing to install on developer machines: no Python, no packages.

A single script, `hooks/cursor-roi.sh` (macOS/Linux) or `hooks/cursor-roi.ps1` (Windows), handles five Cursor hook events. Each event sends one OTLP/JSON span to `<endpoint>/v1/traces`, and AI Center uses it to link each Cursor conversation to the git branches it works on:

| Cursor event | Span | Repository and branch of |
|---|---|---|
| `sessionStart` | `agent_hook.SessionStart` | the project root |
| `beforeSubmitPrompt` | `agent_hook.UserPromptSubmit` | the project root |
| `afterFileEdit` | `agent_hook.PostToolUse` (`tool_name=Edit`) | the edited file's folder |
| `stop` (a turn ends) | `agent_hook.Stop` | the project root |
| `sessionEnd` | `agent_hook.SessionEnd` | the project root |

The script needs only `git`, `curl` and the standard `sh` tools (built-in PowerShell 5.1 on Windows). It prints `{}`, exits 0, and runs git and the POST in the background, so the agent does not wait for the network. The span is sent without the repository fields when git is missing or refuses the folder (for example, another user owns it), outside a repository, and when there is no remote called `origin` or it is a local path.

### What is sent

| Field | Example |
|---|---|
| Event and time | `UserPromptSubmit`, `2026-01-31T09:30:00Z` |
| Conversation id, and a hash of it as the trace id | `c0ffee-1234` |
| Email of the user signed in to Cursor | `dev@example.com` |
| Origin URL, without user name, password, query and fragment | `https://github.com/acme/shop.git` |
| Repository and current branch | `acme/shop`, `feat/cart` |
| Tool, for a file edit | `Edit` |
| Application, subsystem and hook version | `cursor`, `cursor-hook`, `1.0.0` |

It never sends prompt text, code, or the paths of your files. Things to know before you roll it out:

- Each prompt and each edit is one record with a time and an email. Tell your developers, and follow your company's rules for employee data.
- It covers every repository that a developer opens in Cursor on that machine, private ones included.
- The path of the origin URL is sent as it is, after any `insteadOf` rule in the git configuration. Do not keep a token in it.
- The Cursor CLI's interactive chat runs `beforeSubmitPrompt` and `stop` hooks only when the user or the project also has a hook for that event (seen in version 2026.12.29). Without one, a CLI chat sends `sessionStart`, `afterFileEdit` and `sessionEnd`, which still link it to its branch. The desktop app does not have this limit.

You need your Coralogix OTLP endpoint (for example `https://ingress.eu2.coralogix.com:443`, see the [region table](#otlp-ingress-by-region)) and a Send-Your-Data API key. Use one delivery path per machine, the dashboard or MDM. Both together send duplicate spans.

### Cursor Enterprise: team hooks in the dashboard

1. Copy the body of [`hooks/cursor-roi.sh`](hooks/cursor-roi.sh) and set the two values at the top: `CX_ENDPOINT="https://ingress.<region>.coralogix.com:443"` and `CX_API_KEY="<send-your-data-key>"`. Optionally set `CX_APPLICATION_NAME` and `CX_SUBSYSTEM_NAME`. Do the same with [`hooks/cursor-roi.ps1`](hooks/cursor-roi.ps1) (`$CX_ENDPOINT = '...'`, `$CX_API_KEY = '...'`) if you have Windows users.
2. Check each filled script before you paste it. A missing quote makes the shell exit with code 2, which Cursor reads as "block this action", so it can stop every prompt. The first command must print nothing and the second must print only `{}`:

   ```bash
   sh -n cursor-roi.sh
   ```

   ```powershell
   '{}' | powershell -ExecutionPolicy Bypass -File cursor-roi.ps1
   ```

3. In the Cursor dashboard, open **Rules, Commands, Hooks > Hooks**.
4. Add one hook entry per event and operating system, pasting the filled script body each time:

   | Event | macOS and Linux | Windows |
   |---|---|---|
   | `sessionStart` | `cursor-roi.sh` body | `cursor-roi.ps1` body |
   | `beforeSubmitPrompt` | `cursor-roi.sh` body | `cursor-roi.ps1` body |
   | `afterFileEdit` | `cursor-roi.sh` body | `cursor-roi.ps1` body |
   | `stop` | `cursor-roi.sh` body | `cursor-roi.ps1` body |
   | `sessionEnd` | `cursor-roi.sh` body | `cursor-roi.ps1` body |

5. Save. Cursor syncs the scripts to each member's machine (`~/.cursor/managed/team_<id>/hooks/`) and runs them on the next event.

The script body holds your Send-Your-Data key, so Cursor stores the key in its cloud and copies it to each member's machine. Cursor also runs team hooks in its cloud agents.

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

In Jamf, upload `deploy-mdm.sh` as a script and set parameter 4 to `--endpoint=https://ingress.<region>.coralogix.com:443` and parameter 5 to `--api-key=<key>`. `deploy-mdm.sh` does not edit an existing `hooks.json` that it did not write, because merging JSON safely needs jq or Python. In that case it still installs the hook, prints the five entries to add (`{ "command": "./hooks/cursor-roi.sh" }` first in the list under `sessionStart`, `beforeSubmitPrompt`, `afterFileEdit`, `stop` and `sessionEnd`, as in [`hooks/hooks.example.json`](hooks/hooks.example.json)), and exits 1. Once the entries are in place, re-runs succeed.

Windows (Intune, SCCM, or any tool that runs PowerShell as SYSTEM):

```powershell
powershell -ExecutionPolicy Bypass -File deploy-mdm.ps1 -Endpoint https://ingress.<region>.coralogix.com:443 -ApiKey <key>
```

`deploy-mdm.ps1` merges into an existing `hooks.json`: it keeps every other entry, replaces an earlier `cursor-roi.ps1` entry, and saves the previous file as `hooks.json.bak` when it changes something.

Both deploy scripts take optional `--application`/`--subsystem` (`-Application`/`-Subsystem`) and `--target-dir` (`-TargetDir`), and are safe to re-run on every check-in. The installed hook holds the Send-Your-Data key and is readable by every user of the machine, because Cursor runs it as the signed-in user. While an installer runs, its command line, with the key, is visible in the process list and can be in your MDM's logs.

Use a key that can only send data, and rotate it as you do your other ingestion keys. The installers let only root (macOS, Linux) or SYSTEM and Administrators (Windows) change the target folder, so give `--target-dir` (`-TargetDir`) a folder that only Cursor uses. They stop if a standard user owns the existing `hooks.json`, so that an administrator can check that file first.

### Check that it works

1. On one machine, send a prompt in Cursor from a git repository.
2. Look at `~/.cursor/coralogix-hook-last-error.txt` (`%USERPROFILE%\.cursor\coralogix-hook-last-error.txt` on Windows). The hook writes the time and reason of a failed send there, for example `HTTP 401` for a wrong key, and deletes the file after the next good send. The file never holds the key.
3. With no such file, look for the span in the dataset below. If it is not there, open the **Hooks** tab in Cursor's **Customize** page, or its Hooks output channel, to see whether the hooks ran.

On Windows, the hook sends nothing where a policy puts PowerShell in Constrained Language Mode. Allow the script in that policy.

### Where the data goes

Coralogix stores these spans in the `ai.raw.anysphere.cursor.spans` dataset. The dataset is restricted by default: no one can read it until an admin [grants access](https://coralogix.com/docs/user-guides/data-layer/default-dataspace/ai-raw-anysphere-cursor-spans/).

### Uninstall

- **Dashboard:** delete the hook entries. Cursor removes the scripts at the next sync.
- **MDM:** delete `hooks/cursor-roi.sh` (or `hooks\cursor-roi.ps1`) and remove its five entries from `hooks.json` in the folder above. If the file has no other entries, delete it.

### Moving from the earlier Python hooks

These hooks replace the earlier Python package, which sent a trace of 18 Cursor events. These send only what ROI needs, and the earlier traces stop.

Remove the earlier hooks from each machine, or both will run: delete the `coralogix_hook.*` files from `~/.cursor/hooks/`, and remove the entries that run them from `~/.cursor/hooks.json`. You can also delete the `~/.cursor-hook-state` folder. Uninstall the Coralogix extension if you installed the hooks with it.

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

## Tests

```bash
python3 cursor/tests/test_hooks.py
```

The tests run the hooks and the installers against a local receiver. GitHub runs them on Linux, macOS and Windows (PowerShell 5.1) for each pull request.
