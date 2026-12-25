# Daily Time Monitor

A small, local **screen-time limiter for Windows**. It gives a chosen Windows account a live dashboard showing how much time they have used today, warns them when 15 minutes remain, and **hibernates the PC** when the daily limit is reached.

It runs entirely on the PC - no account, no cloud service, no internet connection.

```
+--------------------------------------------------------------+
| Daily PC Time Monitor - Kaira                 13:31:02       |
| Date: 20 December 2026                        LIVE CLOCK     |
+--------------------------------------------------------------+
|  Kaira   [ ALLOWED TODAY: 01:30:00 ]                         |
|  ACTUAL TIME USED TODAY                                      |
|  00:57:14                                                    |
|  USED: 00:57:14                            ALLOWED: 01:30:00  |
|  [############################----------------------------]   |
|  +----------------+  +----------------+  +----------------+  |
|  | ALLOWED TIME   |  | ACTUAL USED    |  | REMAINING      |  |
|  | 01:30:00       |  | 00:57:14       |  | 00:32:45       |  |
|  +----------------+  +----------------+  +----------------+  |
|  Remaining: 00:32:45                                         |
+--------------------------------------------------------------+
```

## Features

- **Live dashboard** - large digital clock, allowed / used / remaining boxes, and a colour-changing progress bar.
- **Counts real usage only** - the timer runs only while the limited account is signed in *and* is the active console user with the sign-in/lock screen not showing. Switching to another user or locking the PC pauses it.
- **15-minute warning** - the tile turns amber and a pop-up alert appears.
- **Automatic hibernation** - at the daily limit the PC hibernates (`shutdown /h`). Waking requires the account password (the installer turns on "require sign-in on wake"). After the PC is woken or restarted, it does **not** hibernate again at the sign-in/lock screen: it only hibernates again when the limited account logs in (or unlocks) and becomes the active user, so an administrator can still use the PC.
- **Resets at midnight** - each day starts fresh automatically.
- **Hard to close** - clicking the X / Alt+F4 is ignored for the limited account, and an admin-protected Scheduled Task restarts the app within one minute if it is force-ended.
- **Autostart at sign-in** - desktop shortcut plus a Startup shortcut plus the watchdog task.
- **Protected program files** - the deployed app is read-only for standard users so it cannot be edited or deleted by the child.
- **One account per install** - run the installer again for another child; each gets its own dashboard, watchdog task, shortcuts and state file.
- **Allow More Time (parent approval)** - a button on the dashboard opens a small parent window. Enter extra minutes (1-1440) and the parent password; the time is added to **today only** and resets automatically at midnight. It works from any Windows account on the PC and does not need administrator rights.
- **Parent password** - stored only as a salted PBKDF2 hash in an administrators/SYSTEM-only folder. Five wrong tries lock the window for 10 minutes. Only an administrator Windows account can set or reset the password (from the dashboard button `SET / RESET PASSWORD`, confirmed with the Windows UAC prompt).
- **Update from GitHub** - the `UPDATE` button on the dashboard downloads the latest version from this repository, checks the package, runs the installer and restarts the dashboard. Windows asks for administrator approval (UAC) first. The daily limit, timer state, today's extra time and parent password are kept.
- **Tamper-resistant approval** - the parent window is owned by a hidden SYSTEM task, not by the child's app, so the password is never written to a file the child can read and the child cannot patch the check.

## Requirements

- Windows 10 or Windows 11 (Home or Pro).
- An **administrator** account to run the installer.
- A separate (ideally standard-user) Windows account for the child, signed in at least once so its profile exists.
- Windows Script Host / `mshta.exe` must not be blocked by policy (default on Windows 10/11).

## Installation

1. On GitHub, click **Code -> Download ZIP** (or download a release ZIP) and extract it to a folder.
2. Double-click **`Install.cmd`**. Windows asks for administrator rights (UAC) - choose **Yes**.
3. Answer the two questions:
   - **Account to limit** - the child's Windows account name (e.g. `Kaira`).
   - **Daily limit in minutes** - press Enter for `90` minutes, or type any value from 1 to 1440.
4. When it finishes, sign in as the child. The dashboard starts automatically.

The installer writes a full log to `Install-Result.txt` next to the script.

### Non-interactive use

Arguments can be passed directly (useful for setting up several children):

```bat
Install.cmd -TargetUser Kaira -Minutes 90
Install.cmd -TargetUser Ashvath -Minutes 60
```

To preview what would be generated without changing the PC:

```bat
Install.cmd -TargetUser Kaira -Minutes 90 -DryRun
```

`-DryRun` writes the rendered dashboard to `build\DailyTimeMonitor-<User>.hta` and makes no task, shortcut or permission changes.

## What the installer does

| Item | Location / name |
| --- | --- |
| Dashboard (rendered for the account) | `C:\Users\Public\Documents\DailyTimeMonitor\<User>\DailyTimeMonitor.hta` |
| Watchdog task | `DailyTimeMonitor Watchdog - <User>` (hidden, runs as the user, starts at sign-in and every minute) |
| Desktop shortcut | `<Child's Desktop>\Daily Time Monitor.lnk` |
| Startup shortcut | `<Child's Startup folder>\Daily Time Monitor.lnk` |
| Timer state (saved every second) | `<Child's profile>\AppData\Roaming\Microsoft\Windows\DailyRunTimer\state.txt` |
| Parent helper script | `C:\ProgramData\DailyTimeMonitor\Tools\ParentHelper.ps1` (`Users`: read & execute) |
| Parent helper task | `DailyTimeMonitor Parent Helper - <User>` (runs as `SYSTEM`, no triggers, started on demand, hidden) |
| Today's extra time | `C:\ProgramData\DailyTimeMonitor\<User>\bonus.txt` (readable by Users, written only by SYSTEM/administrators) |
| Parent password hash, lockout state, log | `C:\ProgramData\DailyTimeMonitor\<User>\secure\` (SYSTEM/administrators only) |
| Update status shown by the dashboard | `C:\ProgramData\DailyTimeMonitor\<User>\update-status.txt` (readable by Users, written by administrators/SYSTEM) |
| Temporary update downloads | `C:\ProgramData\DailyTimeMonitor\Update\` (SYSTEM/administrators only) |
| Permissions on app folder | `Users`: read & execute only; `Administrators` / `SYSTEM`: full control |
| Wake-up sign-in | `powercfg` "require a password on wakeup" set to enabled |

The dashboard itself is a single self-contained `.hta` file rendered from `DailyTimeMonitor.template.hta`. The installer substitutes nine placeholders:

| Placeholder | Meaning |
| --- | --- |
| `@@TARGET_USER@@` | Windows account name to limit |
| `@@TARGET_STATE_PATH@@` | Where that account's timer state is stored |
| `@@ALLOWED_SECONDS@@` | Daily base limit in seconds (`Minutes x 60`) |
| `@@APP_ID@@` | Window title / HTA application id (`Daily PC Time Monitor - <User>`) |
| `@@BONUS_PATH@@` | File holding today's extra seconds (`bonus.txt`) |
| `@@HELPER_SCRIPT@@` | Full path to `ParentHelper.ps1` |
| `@@HELPER_TASK@@` | Name of the SYSTEM helper task (`DailyTimeMonitor Parent Helper - <User>`) |
| `@@UPDATE_STATUS_PATH@@` | File where the updater reports progress (`update-status.txt`) |
| `@@APP_VERSION@@` | Version from the `VERSION` file, shown in the footer |

## Allow More Time and the parent password

**First-time setup (administrator):** sign in with an administrator Windows account, open the installed dashboard by running `mshta.exe "C:\Users\Public\Documents\DailyTimeMonitor\<User>\DailyTimeMonitor.hta"` (or create a shortcut to it), and click **SET / RESET PASSWORD**. Approve the Windows UAC prompt, then enter the new password twice (at least 4 characters) in the helper window. You can repeat this any time to reset a forgotten password; resetting also clears any wrong-password lockout. The `SET / RESET PASSWORD` button is only shown to administrator accounts, and the helper window itself only opens after UAC approval. Close that administrator copy of the dashboard normally when you are done (the close-lock only applies to the child's own account).

**Granting extra time (any account, including the child's):** click **ALLOW MORE TIME** on the dashboard. A small "Screen Time - Parent Approval" window opens on that desktop. A parent types the extra minutes and the parent password and clicks **ALLOW**. On success the dashboard updates within a second with a green `+00:30:00 EXTRA TODAY` badge and the higher allowed/remaining time.

- Extra time is stored with today's date in `bonus.txt`; after midnight the file no longer matches and the allowance returns to the base limit automatically.
- Grants add up on the same day: two 30-minute grants give 60 extra minutes. A single day is capped at 24 hours of extra time.
- **Wrong password:** five failed attempts lock approval for 10 minutes. Reset the password from an administrator account to clear the lock immediately.
- **No password yet:** the window explains that an administrator must set the password first.
- **Why a SYSTEM window?** The helper task runs as `SYSTEM` and opens the password window inside the logged-in user's session (and waits for it to close, so only one window can be open). The password is checked against the PBKDF2 hash in `secure\parent.hash`, and `bonus.txt` is written by the SYSTEM process. The child's account cannot write `bonus.txt`, read the hash, or read the password from disk.
- **15-minute alert re-arms:** if extra time takes the remaining time back above 15 minutes, the warning will appear again later when 15 minutes remain.
- **Hibernation pause:** because the bonus is checked before the limit is enforced, a grant made when the time is up (for example right after waking the PC) is picked up on the next refresh.

## Updating the app

Click **UPDATE** on the dashboard. Any Windows account can click it; Windows shows a UAC prompt and an administrator must approve it. The updater then:

1. downloads the latest package from `https://github.com/jainendernigam/DailyTimeMonitor` (the `main` branch) over HTTPS;
2. checks the ZIP for unsafe paths and validates the new PowerShell scripts before running anything;
3. reads the current daily limit from the installed dashboard and re-runs `Install.ps1` with the same account and limit;
4. replaces the app, helper script, shortcuts, permissions and scheduled tasks, and restarts the target account's dashboard with the new version.

The updater **keeps** the saved timer state (`state.txt`), today's extra time (`bonus.txt`) and the parent password hash (`secure\parent.hash`). Progress and errors appear in the dashboard dialog; details are written to `C:\ProgramData\DailyTimeMonitor\<User>\secure\helper.log` and the last installer log is kept as `secure\update-install.log`.

Notes:

- If you are viewing the dashboard from an administrator account, close and reopen that window after the update to load the new version in your session. The limited account's dashboard is restarted automatically.
- If the limited account is signed out, the new dashboard starts the next time that account signs in.
- The update needs an internet connection and a GitHub repository that is reachable from the PC.
- **Upgrading from a version without the UPDATE button:** install this ZIP once manually with `Install.cmd`; after that, the UPDATE button is available. You can still update manually at any time by downloading the ZIP and running `Install.cmd` again - re-running the installer preserves the timer state, bonus and parent password.

## How the timer behaves

- The dashboard ticks once per second and saves the accumulated seconds to the account's `state.txt`.
- Time is added only when the app's own Windows user **is** the limited account **and** that account is the active console user.
- If the gap between ticks is longer than 15 seconds (sleep, hibernate, clock change), that gap is ignored rather than counted.
- When 15 minutes (900 s) remain, the tile turns amber and a 20-second pop-up alert is shown once.
- When the limit is reached, the tile turns red and the PC hibernates. Signs of life are checked every second; if the PC is woken while the limit is still reached that day, it does **not** hibernate again at the lock/sign-in screen - it waits until the limited account logs in or unlocks and is the active console user, then hibernates again. Other accounts (for example a parent administrator) can sign in and use the PC normally; the timer stays paused for them.
- Extra minutes granted with ALLOW MORE TIME are added to the allowed total before the limit is checked, so the PC keeps running (or stops hibernating) while any extra time remains.
- After midnight the accumulated time and extra time reset to zero.

## Uninstalling

Double-click **`Uninstall.cmd`**, enter the child's account name (or press Enter after typing it), and confirm UAC. It removes both scheduled tasks (watchdog and parent helper), shortcuts, the deployed app folder, that account's parent data (`C:\ProgramData\DailyTimeMonitor\<User>` - including the password hash and today's bonus) and the shared helper/update folders when no other accounts use them. The saved timer state is kept unless you delete:

```
<Child's profile>\AppData\Roaming\Microsoft\Windows\DailyRunTimer
```

## Limitations and notes

- **Not a security boundary.** This is a strong deterrent for a typical child account, not a sandbox. A determined child with administrator rights (or who can boot from USB / use another admin account) can bypass it. The timer state file lives in the child's own profile and is writable by that account.
- **Parent password strength.** The parent password is verified with PBKDF2 (60,000 iterations, random salt) and five wrong tries trigger a 10-minute lockout. Choose a password the child cannot guess, and keep the administrator account password-protected - if the child can approve UAC they can reset the parent password.
- **The approval window is owned by SYSTEM.** While it is open, the child cannot read the password from it or close it with Task Manager, but the parent should still enter the password with the child not watching the keyboard.
- **Password on wake** relies on the child's account having a password and on the PC's sign-in settings. If the child's account has no password, waking will not ask for one - set a password for that account.
- **Fast Startup / shutdown** does not end `state.txt`; it is saved every tick.
- **`mshta.exe` is a legacy component.** It ships with Windows 10 and 11 and is fine for personal use, but future Windows updates or corporate policies may disable it.
- **One dashboard per account.** Installing for another child creates a separate copy and task; the two run independently.
- **Updates come from GitHub.** The UPDATE button requires an internet connection and administrator approval (UAC); it always installs the latest `main` branch of this repository. If the PC is offline or GitHub is unreachable, the dashboard stays on the installed version and shows an error.
- **Timer accuracy** is about one second. Counting only the active console user means the timer pauses if the child locks the screen or switches user.

## Repository layout

```
DailyTimeMonitor-GitHub/
|- Install.cmd                    double-click installer entry point
|- Install.ps1                    elevated installer (deploy, ACLs, shortcuts, tasks, power setting)
|- Uninstall.cmd / Uninstall.ps1  removes everything for one account
|- DailyTimeMonitor.template.hta  dashboard + timer engine (placeholders filled at install)
|- ParentHelper.ps1               password helper and GitHub updater (approval window as SYSTEM, password/update windows after UAC)
|- VERSION                        app version shown in the footer and used by the updater
|- LICENSE                        MIT
`- README.md
```

To change the look or behaviour of the dashboard, edit `DailyTimeMonitor.template.hta` (leave the `@@...@@` placeholders in place), bump `VERSION`, then run `Install.cmd -DryRun` to preview and `Install.cmd` to redeploy. To publish an update, commit and push to `main`; installed copies pick it up when someone clicks **UPDATE** (or re-runs `Install.cmd`).

## License

MIT - see [LICENSE](LICENSE).
