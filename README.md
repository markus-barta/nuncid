<p align="center">
  <img src="docs/screenshots/hero-261216115458.0.0.png" alt="Nuncid — point at a ticket and know what matters" width="100%">
</p>

<p align="center">
  <a href="https://github.com/markus-barta/nuncid/releases/latest"><img src="https://img.shields.io/badge/release-261216115458.0.0-0A84FF?style=flat-square" alt="Latest release 261216115458.0.0"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-111827?style=flat-square&logo=apple" alt="macOS 13 or newer">
  <img src="https://img.shields.io/badge/Swift-5.10-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.10">
  <img src="https://img.shields.io/badge/OCR-local-22C55E?style=flat-square" alt="Local OCR">
  <img src="https://img.shields.io/badge/lookups-read--only-22C55E?style=flat-square" alt="Read-only lookups">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-0A84FF?style=flat-square" alt="GNU AGPL v3.0"></a>
</p>

<p align="center">
  <strong>Ticket context, right where you point.</strong><br>
  <strong>Nuncid</strong> (pronounced <strong>NUN-sid</strong>) is a private macOS menu-bar utility that turns nearby issue references into useful, navigable cards.
</p>

<p align="center">
  <a href="https://github.com/markus-barta/nuncid/releases/latest"><strong>Download the latest release</strong></a>
  &nbsp;·&nbsp;
  <a href="#build-from-source">Build from source</a>
  &nbsp;·&nbsp;
  <a href="CHANGELOG.md">Release history</a>
</p>

## Look once. Keep moving.

Click Nuncid or use the activation shortcut to toggle **detection ON/OFF**. ON immediately opens an inspection window and keeps it visible. Apple Vision discovers ticket references progressively outward from the pointer, then scans the other awake displays one by one. Each display keeps its own markers. References to the same ticket share a lookup when they have the same destination. Nuncid checks nearby candidates first through your existing Paimos and GitHub sessions. Hovering prioritizes a pending ID and opens its cached card. Turning detection off stops scans and automatic ticket lookups. You can still look up a key by hand.

<p align="center">
  <img src="docs/screenshots/workflow-261216115458.0.0.png" alt="Nuncid shows a single card for the ticket under the pointer" width="100%">
</p>

**Single ticket** shows the key, source, status and title for the ticket you point to. Click the card to type or paste a ticket. Pin it to keep it open when you turn detection off. If a lookup misses, use **Retry** on the card. For a ticket on screen, Nuncid names a missing command if every lookup reports the same one.

Choose **Settings → Pinned Card → Card view → Browse** for neighboring tickets, result arrows and wheel navigation. Switch back to **Single ticket** at any time. Nuncid remembers your wheel modifier and neighbor count. Upgrades keep Browse for people who customized either value.

All visible candidates use three quiet frame styles—no status badges:

- **Unchecked / checking:** gray dashed outline, 70% opacity.
- **No verified match:** dark-gray outline with a diagonal strike-through at 50% opacity.
- **Verified Paimos or GitHub match:** green outline with a 10% green fill.

The selected source uses a slightly thicker outline, without changing your configured opacity or adding glow. Frames have 3 extra screen points of headroom at the top; the bottom edge and OCR coordinates stay fixed.

In **Single ticket**, scrolling never switches results or projects. In **Browse**, the ticket key and first title line move between the neighboring rows and the primary card. Long titles expand after the movement ends.

Both views keep Close on the left and the project arrows and pin on the right. Pinning keeps these controls in place.

## Every card points back to its source

The active source remains emphasized for as long as its card is visible. All candidates are marked during exploration—there is no pinned-only visibility switch. A pending selection shows “Checking…” rather than inventing ticket content.

<p align="center">
  <img src="docs/screenshots/lookup-highlight-261216115458.0.0.png" alt="Three badge-free detection styles: gray dashes, dark-gray diagonal, and green fill" width="100%">
</p>

Markers ignore mouse input, do not animate, and remain excluded from screen capture. Source scrolling or Space changes invalidate stale coordinates immediately. After a short settling delay, Nuncid rediscovers visible IDs and reanchors their markers while keeping the card and cached results. **Refresh when the source window changes** in Detection settings is off by default, including after upgrades: changing terminal/TUI window titles no longer repeatedly restart discovery. Enable it to rescan on source-window changes, or toggle detection off and on for a fresh scan. Off-screen IDs lose only their outline after refresh.

## Your shortcuts. Your card.

**Already know the ticket key?** With detection off, choose **Look Up a Ticket…** in Settings or right-click the menu icon and choose the same command. Type a key such as `SAMPLE-42` and press Return, or paste a ticket link. Opening the card requires no Screen Recording access, starts no scan and leaves your clipboard alone. An existing pinned card keeps its contents. Turning on detection still requires Screen Recording.

**Can’t see the menu icon?** If Nuncid is running, open it again from Spotlight or Finder to bring Settings forward. The first launch stays quiet. In **Settings → Detection**, choose **Start Detection** and pause over the window you want to scan. If you see **Review Access…**, check Screen Recording in Privacy first. **Stop Detection** also works while detection is paused and keeps a pinned card open.

Left-click the menu icon to **turn detection ON**. The window appears immediately. Scanning starts when you leave the menu bar and pause over content for 0.35 seconds or click it. Menu-bar numbers never become the target, and the wait does not expire. A second left-click turns detection OFF. Right-click still opens the menu without changing detection. A click or partial hover from before a permission or desktop pause cannot select a target after the pause. Target clicks pass through, so hover over links you do not want to activate. The shortcut uses the same toggle and starts at the pointer when it is over eligible content.

Detection settings expose the shortcut, **hover delay (default 100 ms, 0–500 ms)** and **parallel lookups (default 3, 1–5)**. Upgrades keep your shortcuts and unrelated preferences. A legacy Off setting disables the shortcut once on upgrade. **Restore Detection Defaults** resets the shortcut, hover delay, parallel lookups and window refresh. It leaves detection on or off as you chose and keeps your pinned card open. Close stops detection and closes even a pinned window. Escape clears active text entry first. Once you submit a ticket, an hourglass beside the key means it’s still loading. Escape cancels that lookup and turns detection OFF, keeping your previous pinned ticket. Typing, scrolling, no-match results and completed discovery never disable detection. Detection pauses when you lock the Mac, switch users, put the displays to sleep or lose capture permission. If you left detection on, it scans the visible desktop again once access returns. App launch starts OFF. Settings apply immediately, and appearance previews use only local sample data.

**Detection Frames** settings configure each state's outline color/opacity and fill color/opacity. Strike-through is available **only for no-match results**, with its own on/off toggle, color, and opacity. Pending/checking and verified matches never have a diagonal, even if older saved settings enabled one. Changes update visible markers immediately—without OCR or tracker requests. A local preview shows normal/selected frames; reset one state or all marker styles without resetting other preferences.

<p align="center">
  <img src="docs/screenshots/settings-markers-261216115458.0.0.png" alt="Detection frame colors, opacity, and independent diagonal strike-through settings" width="100%">
</p>

| Idle | Exploring | Ticket found |
| --- | --- | --- |
| <img src="docs/screenshots/menu-hover-off-0.3.2.png" alt="Dimmed Nuncid menu bar icon: hover is off" width="40"> | <img src="docs/screenshots/menu-hover-on-0.3.2.png" alt="Filled viewfinder menu bar icon: hover is on" width="40"> | <img src="docs/screenshots/menu-ticket-found-0.3.2.png" alt="Checkmark menu bar icon: ticket found" width="40"> |

<p align="center">
  <img src="docs/screenshots/settings-showcase-261216115458.0.0.png" alt="Nuncid activation and card appearance settings" width="100%">
</p>

In **Browse**, the card keeps adjacent ticket IDs visible when available, even in a short window. Choose a text size, density and surface in **Settings → Appearance**. These preferences define the **100% baseline**.

Drag the detection label or the space beside it to move the window. Move the pointer inside to reveal the zoom controls. A grip appears between the label and the arrows when there’s room. The **−** and **+** controls change zoom in 10-point steps from **30% to 300%**. The top-right corner stays in place when space permits, so you can click again without chasing the button. The card scales to fit the available space without scrollbars. Click the percentage to reset to 100%. With the card focused, press **⌘+** or **⌘=** to zoom in, **⌘−** to zoom out and **⌘0** to reset.

At small sizes, a summary keeps the ticket key, title and source link readable. Browse also shows adjacent IDs. Hover over the ticket or use VoiceOver to read its full title, details and metadata.

<p align="center">
  <img src="docs/screenshots/inspection-zoom30-261216115458.0.0.png" alt="Inspection window at 30% zoom with a single ticket below the full-size header" width="28%">
  <img src="docs/screenshots/inspection-zoom300-261216115458.0.0.png" alt="300% zoom with the card scaled to fit the display" width="68%">
</p>

## Screen Recording setup

Without screen access, the inspection window shows three clear steps:

1. **Open System Settings** at Screen Recording.
2. **Drag Nuncid into the list**, then enable its switch. The small helper offers
   the running app directly, so there is no need to find it with the + button.
3. If Nuncid confirms access, the helper closes and you’re done. Otherwise,
   choose **Restart Nuncid** after allowing access. If the guide shows
   **Open Updates**, review the update there. Choose **Restart to Update** for
   the release shown when it’s ready. If the check ends without an update,
   **Restart Nuncid** becomes available again.

The helper appears below or beside System Settings where space permits, with an
on-screen fallback for smaller displays. Its arrow gently pulses unless Reduce
Motion is enabled. Detection stays paused until access is available. Restarting
preserves your settings and the installed app identity. If Nuncid can’t prepare
a restart, it stays open and explains why.

If macOS still lists Nuncid after an update but access no longer works, choose
**Verify access** with another app’s window visible. **Remove old approval…**
asks for confirmation and rechecks access before removing only Nuncid’s entry.
You can then add the app again and restart it.

<p align="center">
  <img src="docs/screenshots/permission-guide-261216115458.0.0.png" alt="Three steps to enable Screen Recording: open settings, drag Nuncid, restart" width="65%">
  <img src="docs/screenshots/permission-helper-261216115458.0.0.png" alt="Compact Nuncid app drag source beside System Settings" width="33%">
</p>

## Quiet updates

In **Settings → Updates**, choose daily or weekly checks, check manually, or turn off **Download updates automatically**. Automatic downloads are on by default. **Settings → Developer** adds hourly and five-minute checks for testing. Turning Developer mode off resets either testing interval to daily.

Right-click the menu icon to see the installed version, update status and whether automatic checks are on. After a relaunch, the last check attempt shows when Nuncid tried to check. Only a successful check can confirm that you’re up to date. While Nuncid downloads and verifies an update, the status line shows the new version when known. Once it’s ready, an up-arrow appears on the icon. Choose **Restart to Update** to install it now, or quit normally to let it install on exit. Nuncid won’t interrupt your work with an automatic restart. If an update finishes staging while the menu is open, a previous check or retry command cannot restart the app. Reopen the menu to choose the newly available release. You can retry failed checks and downloads from the same menu.

If the menu says **Update couldn’t be verified**, choose **Retry Update** to check again or wait for a later release.

The feed and archives require Ed25519 signatures. Update requests contact GitHub;
no screenshots, OCR, ticket content, or system profiles are sent. Source builds,
read-only copies, translocated apps and package-manager installations explain why
self-updating is unavailable. Install the packaged app into Applications to use updates.

## What changed—and why it feels better

The app’s **Version History** explains each release in concise, positive human language. Open it from the menu, About window, or by clicking the version in Settings; your running version is always highlighted.

<p align="center">
  <img src="docs/screenshots/version-history-261216115458.0.0.png" alt="Nuncid Version History with the current release highlighted and benefit-led notes" width="100%">
</p>

## Smarter resolution, fewer wrong guesses

### Context-aware discovery

Screen discovery now has a deterministic classification stage before lookup.
Complete PR/run command syntax, supported GitHub/Paimos URLs and explicit project
keys take precedence. Percentages, times, dates, quantities, counters, structural
JSON values, paths and model-name fragments do not become automatic ticket lookups.
Issue labels use nearby text in the same window. A unique GitHub pull or workflow-run URL, or an explicit `--repo` on that number, covers every mention of that number in that window, including `gh pr view`, `checks`, `diff`, and `merge`. Another window never contributes a repository. If overlapping scans of the same PR or run point to different repositories, check the suggested destination before choosing **Look up on github.com**. If the destination is unclear, paste the full GitHub link. Clipped
crop-edge identifiers and incomplete repository names are withheld until complete context is available. At most eight targeted context rereads per viewport refresh can recover a repository that sits outside the first discovery tile. Pictured commands are never executed.

A plausible reference without a unique type/repository/project remains gray and
unresolved. Nuncid keeps the original scope even on retry. Add nearby context or paste a complete typed reference.
Intentional pinned number entry remains separate and keeps its explicit project.

GitHub lookups use github.com. A full GitHub link, a host-qualified repository flag
or a built-in project mapping supplies that destination. If a command or label gives
only an owner and repository, Nuncid waits for you to choose **Look up on github.com**
unless a matching GitHub link establishes the host. Check the full destination on
the card. If the address is too long to fit, **Review Target…** shows it in full
before you decide. This choice applies to the displayed reference only. For a repository on another host, leave the card
unconfirmed and use that host directly.

GitHub Actions runs have their own identities and read-only summary adapter.
`gh run view <id> --repo github.com/<validated-repository> --json <fixed-summary-fields>`.
The preview includes title/workflow, status/conclusion, branch/commit, timing and
link. Nuncid never executes pictured commands or downloads logs or artifacts.
Paste one reference at a time. A Paimos link uses only the tracker configured
for that address, including its aliases. Unrecognized or mixed links stop with
a message. GitHub PR and run links and scoped `gh` commands use the same
classification rules as screen references.
You can paste a GitHub **Files changed** link, including a link to a single
commit in a pull request. The card shows the pull request. Nuncid skips the
commit hash and does not verify which commits belong to the pull request.
Run, PR and repository cache identities are distinct.
On a GitHub card or while a GitHub lookup is pending or unsuccessful, enter a full ticket key or paste a GitHub link. A bare number or project arrow cannot reuse a previously saved ticket. You can still choose a project first and then enter its number. If typing digits cancels a pending GitHub lookup, dismiss the hint before typing a new number on the previous card.

Hover over a reference again or navigate back to it to refresh an expired card.
Active runs expire after 30 seconds, completed runs after 5 minutes, and tickets
and PRs after 15 minutes. Reading a cached card keeps its original expiry.
Leaving the pointer still does not poll for updates.

<p align="center">
  <img src="docs/screenshots/workflow-run-261216115458.0.0.png" alt="GitHub workflow run summary with status, branch, commit, duration and link" width="70%">
</p>

Automatic discovery no longer uses global project history to turn unrelated numbers into tickets. Intentional pinned number/project entry remains available separately, and Nuncid never fabricates a “maybe” result.

- At launch and when detection starts, Nuncid discovers projects across the profiles in **Settings → Trackers**. It reads up to three profile lists in parallel and reuses a complete list for up to five minutes. Project discovery has its own limit so known tickets can load while it runs. If a profile fails, its last working projects remain available offline. The next request can retry after 30 seconds.
- A new key on screen can trigger discovery once the last check is 30 seconds old. If a complete list has no matching project, Nuncid can remember the miss for up to five minutes from that check. Use **Refresh Projects** to clear remembered misses and check immediately. A check already in progress for the same profiles is shared.
- For a plain key such as `HNET-130`, Nuncid checks the profiles that list its project, within the parallel lookup limit. In **Single ticket**, a key with several possible owners asks you to choose a matching tracker. Click a tracker or select it with the arrow keys and press Return. In **Browse**, scroll through the verified results. The source label identifies the tracker. Explicit issue URLs stay on their instance. A manual key goes to its only known owner. For an unknown project, Nuncid can use a sole configured profile. If several trackers are possible, the card asks you to choose one before sending the key. A number continues the visible ticket on the same tracker. Nuncid never retries a manual lookup on a different profile.
- Add additional local `paimos` profile names in Trackers. Existing local authentication is preferred; credentials stay in the CLI’s Keychain, and the local profile determines its API server. Each instance can have several HTTPS browser endpoints: add or remove endpoints and choose **Make Primary** without replacing the instance. The first endpoint opens the canonical ticket at `<primary>/p/<PROJECT>/<KEY>`; every endpoint recognizes both AEON and legacy `/issues/<KEY>` links on screen. A shared endpoint on two instances is ambiguous and triggers no lookup. Before removing a browser link, Nuncid shows which address will open tickets afterward and asks you to confirm. Removing the last link keeps local project discovery and ticket reads available.
- New installs use the AEON endpoints for PPM and PMA, with their legacy hosts retained as recognition aliases. Upgrades migrate only the exact old default URLs once; custom URLs and an empty browser configuration remain as saved. Browser endpoints require HTTPS without credentials, query or fragment.
- Move the popup by dragging the detection label or empty space in its top header. Pin, close, navigation and zoom controls remain clickable.
- Explicit GitHub pull-request URLs route directly to their repository, and one unique URL covers the other mentions of that pull request in the same window. Nuncid checks the returned repository and number before showing a match. After a repository transfer or rename, use the current URL.
- Bare numbers need attached reference evidence and a unique local scope; ordinary numbers receive no marker and no lookup.
- For GitHub lookups, Nuncid identifies one repository from a known project, a repository reference, a `github.com` URL, or an explicit `--repo` or `-R` option. An arbitrary file path cannot supply a repository.
- Nuncid remembers the project and number of the last verified ticket you viewed, including by hovering. When you open **Look Up a Ticket…**, an empty card shows which saved project a number will use. Typing just a number can start that lookup after a short pause. With no saved project, including just after **Forget Titles & Context**, Nuncid asks for one first. Choose a project or enter a full key. If the project has no known owner or its tracker has changed, confirm a tracker before sending the number. For tickets saved by an older version, Nuncid may ask once after upgrading. On a fresh manual card, the result arrows and wheel stay inactive after the first match. Your next draft or pending lookup stays intact. You can still switch projects when they’re available. After a miss, the card keeps the attempted key temporarily so you can correct the number or try another project. If the next number would go to a different tracker, Nuncid asks you to confirm. Closing the card leaves your last confirmed selection intact.
- If Nuncid can’t find `paimos` or `gh`, the card names the missing command. **Lookup timed out** means the local command exceeded its deadline. **Reply too large** means Nuncid discarded the entire response. Neither tells you whether the ticket exists. After any failed manual lookup, choose **Retry** to check the same tracker and key or the same GitHub repository and pull request or run immediately. If a long name won’t fit, choose **Review Target…** to see it in full, then **Retry** or **Cancel**. Retry skips only that destination’s cached miss. Typing a new key, leaving the failed result or changing trackers retires the button.

## Private by construction

The screen crop and Apple Vision OCR stay in the Nuncid process. No screenshot is saved or uploaded. No pixels, OCR text, or ticket content are sent to an AI model, and there is no telemetry.

Nuncid launches only local, read-only commands:

```text
paimos --instance <configured-name> --json project list --all
paimos --instance <configured-name> --json issue get <key>
gh pr view https://github.com/<owner>/<repo>/pull/<number> --json …
gh run view <id> --repo github.com/<owner>/<repo> --json …
gh auth status --hostname github.com --active --no-refresh
```

Nuncid accepts up to 4 MiB of command output for one ticket, pull request or run,
and 16 MiB for one profile’s project list. Larger replies are discarded in full.
If a project list is too large, Trackers reports it and keeps that profile’s previous list.

Those tools use your existing credentials for read-only lookups. Paimos requests project lists and can send ticket keys to configured trackers. GitHub can receive the repository name and a pull request number or workflow run ID. These identifiers can come from detection or manual entry. Nuncid never writes to either service. Scan and lookup-marker panels opt out of screen capture.

Detection scans awake displays in sections and may reread a wider area for context. It compares the front window’s title for changes only when **Refresh when the source window changes** is on. This option is off by default. Nuncid checks the Screen Recording switch once a second on an unlocked, awake desktop. It also checks whether macOS exposes window titles, without keeping their text. Once access is confirmed and detection is off, the window-list checks stop unless source markers or Settings are visible. Opening the menu, starting detection, returning to the app, unlocking or changing displays or Spaces rechecks access. Manual ticket entry uses no foreground app identifier or window title.

Nuncid caches lookup results on this Mac. Each saved snapshot can contain titles, excerpts and identifiers. A save drops expired entries. When the last usable result or miss expires, Nuncid removes the snapshot while running or on its next launch. An older entry can remain stored until then, even though Nuncid no longer uses it for lookups.

Nuncid remembers one pinned ticket with its project, number and confirmed tracker on this Mac. Lookups no longer use or update the project history for individual apps or tracker profiles. Existing history stays on your Mac until you choose **Settings → Privacy → Forget Titles & Context** or change a tracker profile or browser endpoint. Both actions also clear cached results and remembered choices.

Opening **Settings → Developer** checks locally for installed tools and configured profiles. **Check github.com sign-in** asks the GitHub CLI to contact github.com for the active account with credential refresh disabled. Nuncid discards the output and uses only the exit status. **Sign-in not verified** can mean the network is unavailable or the CLI is too old for this check.

**Developer mode** keeps up to 24 recent decisions with their IDs and 16 error notes in memory. Turning it off, choosing **Clear notes** or **Forget Titles & Context**, changing a tracker profile or browser link, or quitting Nuncid clears those notes. Tool error notes use fixed descriptions and omit the original output.

For updates, Sparkle fetches Nuncid’s signed update feed and release archive from GitHub over HTTPS. These requests include no screenshots, OCR text, ticket content or system profiles. You can turn off automatic checks in **Settings → Updates**.

## Install

1. Download the current build from [Latest Release](https://github.com/markus-barta/nuncid/releases/latest).
2. Move `Nuncid.app` to `~/Applications` or `/Applications`.
3. Open Nuncid. Public GitHub builds are currently locally signed and not notarized, so macOS may block the first launch. If it does, open **System Settings → Privacy & Security**, find the Nuncid notice, and choose **Open Anyway**. Only override this protection for the app downloaded from this repository’s release page; Apple explains the same process in [Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac).
4. Grant Screen Recording when macOS asks.
5. Make sure `paimos` and/or `gh` are authenticated for the sources you use.

Default commands:

| Command | Shortcut | Behavior |
| --- | --- | --- |
| Detection | `⌥Space` | Toggle detection ON/OFF; OFF preserves a pinned window. |
| Pin / direct open | `⇧⌥Space` | Pin, focus or unpin the card. Opening a new card this way starts detection or offers Screen Recording setup. |

Both shortcuts are fully configurable. F1 through F20 work without modifiers; regular keys require a safe global modifier. The native recorder reports unsafe choices and conflicts directly in Settings.

## Inspection navigation

| Input | Result |
| --- | --- |
| Wheel in Browse | Visit matches and pending IDs. Skip unsuccessful IDs. |
| `⌥` + wheel in Browse | Also include unsuccessful IDs and deliberately retry a selected miss. |
| Project arrows in either view, or `⇧` + wheel in Browse | Keep the number and try another project. If you wrap back to the same ticket on a different tracker, confirm the tracker first. |
| Chosen modifier + wheel anywhere in Browse | Select another result while any app remains active. |
| Type digits | Pause briefly to look up that number in the current project. If you switch windows mid-entry, the card keeps your draft. Click back and press Return or keep typing. A comma or period pauses lookup. Backspace corrects the draft and Escape clears it. Holding Command, Option, Control or Shift with Delete pauses automatic lookup and keeps the draft intact. |
| Type a complete key such as `SAMPLE2-42` | The hyphen switches to exact entry. Press Return to look up the whole key or Escape to cancel. |
| Type letters | Preview the closest project. Pause briefly or press Return to apply it. A Return symbol beside a suggestion means Nuncid needs confirmation before looking it up. Confirm if a refresh changes the suggestion or the same ticket would go to a different tracker. |
| Paste `PHAROS-203`, `#203`, or `203` | Look up a key, or a number in the current project. |
| Paste a tracker link, a PR/run URL or a scoped GitHub command | Look up one reference on its specified tracker or repository. |
| ↑ or ↓, then Return | When asked, choose the tracker that should receive the ticket key. You can also click it. |
| Return or keypad Enter | Apply the previewed input or confirm a highlighted tracker. Use the key without Shift, Command, Option or Control. |
| Escape | Cancel a tracker choice or clear active input first. Otherwise turn detection OFF, cancel a ticket marked with an hourglass and keep a pinned window. |

Control-click the source label on the current result or use its VoiceOver actions. **Copy Ticket Key** copies a confirmed Paimos key even without a browser endpoint. **Copy Link** uses the configured primary ticket address or a verified GitHub pull request or run URL. The label briefly confirms the copy or reports a failure. Clicking a link normally still opens it.

Only an explicit Copy action puts the reference on this Mac’s clipboard. Nuncid writes plain text, excludes titles and descriptions, and requests local-only storage. Other apps on this Mac can read the clipboard.

The focused card reads the clipboard once per press of ⌘V, ⇧⌘V or ⌥⇧⌘V. Other Command-V combinations pass through.

Typing is captured only while the inspection window is focused. In **Browse**, global wheel navigation is passive. Nuncid responds to the configured modifier without consuming the active app’s scroll event. While you scroll outside the card, it fades to 50% opacity; it returns when scrolling settles or the pointer re-enters. Reduce Transparency keeps it opaque.

## Build from source

You need macOS 13 or newer, a Swift 5.10 toolchain, and authenticated `paimos` / `gh` installations for the sources you want to resolve.

```sh
swift build
./scripts/test.sh
./scripts/package-app.sh
open dist/Nuncid.app
```

The packaging script stages `dist/Nuncid.app` outside SwiftPM's cleanable build directory. It derives the build number from Git history and, by default, applies a stable local designated requirement so the ad-hoc identity stays the same across rebuilds. macOS can still leave the Screen Recording switch on for a binary it no longer authorizes; Nuncid checks whether macOS exposes titles for other windows. If access is stale, it asks you to remove Nuncid and allow it again. Developer ID signing is what makes that grant follow an update. If the default SDK needs the SwiftUI macro plugin and the selected toolchain does not include it, tests and packaging build against the newest older SDK that still declares `@State` as a type. Xcode’s toolchain plugin keeps the default SDK. The package records whether it was signed locally or with Developer ID; signature verification is not presented as notarization.

All menu-bar states use native monochrome template rendering: macOS chooses
contrast for the current menu-bar background and menu highlighting. Hover and
match states remain distinguishable by shape, without forcing accent or text
colors from the app's appearance.

## Versions and updates (NUNCID-110)

**Upgrading from 261011185725.0.0 or earlier?** Download the ZIP and its
matching SHA-256 file from the [latest release](https://github.com/markus-barta/nuncid/releases/latest)
once. Older checkers reject the new scheme. In the download folder, run
`shasum -a 256 -c Nuncid-VERSION.sha256` using the downloaded checksum
filename. Proceed only if the matching ZIP reports `OK`. Quit Nuncid, expand
the ZIP and follow the installation instructions above. Future updates use
the signed Sparkle feed. The app is locally signed without an Apple Team ID
or notarization.

Nuncid reserves **INSPR-CalVer3** versions once in UTC as `YYMMDDhhmmss.0.0`.
`VERSION` is authoritative. `Sources/Nuncid/Resources/Release.json` records
the scheme, stable sequence and earlier migration boundaries. INSPR-CalVer2
began at **260911101807.0.0**, sequence **26**, following the final
INSPR-CalVer1 release **26.09.11.10.11.21**, sequence **25**.
INSPR-CalVer2 and INSPR-CalVer3 share the same ordering. The updater
requires the coordinate and sequence to agree and rejects unknown schemes.

Settings, About, Version History and the menu show the date and time in UTC.
Hover or focus to reveal seconds. Click a standalone version to copy its
full value including `.0.0`. In navigation rows, use **Copy Version** in
the context menu. Tooltips and accessibility labels include the exact
version and UTC time. Older formats retain their original presentation.

Every build verifies the offline INSPR presentation bundle from
`inspr-at/inspr` at `01b3080948c21899cbbacbfa3447da6799af1b56`.
The native adapter uses tabular digits, the pinned separators and opacity,
and an Oklab mix with the macOS accent color. No configuration is fetched
at runtime.

macOS maps both fixed-width schemes to `YYYY.(100×MM+DD).T`, where `T` is
seconds after midnight plus one. Both the canonical coordinate and its scheme
are embedded beside this compatibility representation. Round-trip tests cover
every supported date and every second of a day; consumers never infer the
scheme from the macOS string. `CFBundleVersion` remains the Git commit count.
To roll back, quit Nuncid and restore an exact previously verified signed app
from its immutable ZIP and recorded digest. Keep its original version and
settings domain; a rollback does not rename releases or reset ordering.

### Earlier SemVer-to-v1 transition

**1.2.1 is a SemVer compatibility bridge.** The 1.2.0 checker rejects calendar
tags and cannot discover the new releases. A manual download of the current
release works directly; alternatively, install 1.2.1 to regain in-app update
discovery, then follow its calendar-release link. Keep the
[1.2.1 bridge release](https://github.com/markus-barta/nuncid/releases/tag/v1.2.1)
available for older installations even after the latest release changes.
Earlier bridge builds have frozen legacy inventories: download the latest
hotfix directly if their checker reports unavailable. The last legacy anchor
is 1.2.3 (sequence 19).

The bridge recognizes only the explicit legacy release inventory without
metadata. Calendar v1 releases require exactly one closed
`nuncid-release-metadata` HTML comment in their GitHub release body, containing
`version-scheme: inspr-calendar-v1`, `version: <canonical coordinate>`,
`release-channel: stable`, and `release-sequence: <ordinal>`. The sequence must
start at 20 after the 1.2.3 target-selection hotfix (legacy sequence 19);
1.2.1 and 1.2.2 remain sequences 17 and 18. Missing, malformed, unknown, or
inconsistent metadata makes update status unavailable rather than guessing.
Calendar date order and sequence order must agree; an older release is never
offered as an update. This check links to downloads; it does not install them.

The first calendar coordinate is **26.09.06.17.55.27**, sequence **20**, reserved
once in UTC. `VERSION` is authoritative; `Sources/Nuncid/Resources/Release.json`
is its consistency-checked runtime metadata mirror and pins the migration anchor.
That first reservation was retired after a packaged self-test failure and was
never published or installed. The successor is **26.09.06.19.36.59**, sequence
**21**; the retired ordinal remains recorded rather than reused. Legacy parsing
stays supported until a separately approved closeout.

macOS requires a three-numeric-component `CFBundleShortVersionString`. Its local
compatibility representation is `YYYY.(100×MM+DD).T`, where `T` is zero for a
short coordinate or seconds after midnight plus one for a long coordinate.
Thus short form and long midnight remain distinct. Executable round-trip tests
cover every supported date and every second of a day. This is **not SemVer** and
is never used for update ordering. `CFBundleVersion` remains the increasing Git
commit count; the canonical version and scheme are separately embedded in the
signed bundle, runtime record, release body, and immutable release-set manifest.

## Release and visual workflow

[`VERSION`](VERSION) is the source of truth for the packaged version; [`CHANGELOG.md`](CHANGELOG.md) keeps the user-visible history.

```sh
./scripts/bump-version.sh calendar "Short user-visible release summary"
```

Add the matching benefit-led entry to `ReleaseHistory.swift`, then capture and compose the new interface before running consistency-gated tests:

The **Capture release visuals** workflow can perform capture on a GitHub Mac
runner, keeping test windows off your own displays. It runs on `release/**`
branches and can also be dispatched manually. Download its `release-visuals`
artifact into `docs/screenshots` and review those images before sealing a candidate.

```sh
./scripts/capture-release-shots.sh
swift scripts/render-marketing-shots.swift
./scripts/test.sh
# Review and commit the complete source/visual tree before sealing a candidate.
# Dispatch the protected release-signing workflow for archive/feed signing.
./scripts/package-app.sh release
```

Release PRs test and verify a portable app without receiving signing secrets.
After the exact source passes the recorded review gate and CI, dispatch **Seal
reviewed release candidate** with that full source SHA on the same workflow ref.
The workflow signs the archive and feed, verifies both with the committed public
key, and retains the ZIP, checksum, appcast and manifest as
`nuncid-release-candidate`. **Promote those exact bytes**, rather than rebuilding.
Tag the manifest's source commit once merged; verify the merged source tree matches.
A changed sealed candidate requires a new coordinate; do not rerun packaging under
its old one. Failed candidate bytes must also be preserved for audit.

The dedicated machine-owned Ed25519 key is retained by the owner in restricted
local storage pending owner-managed archival. Its CI delivery copy
is the `release-signing` **environment** secret `NUNCID_SPARKLE_PRIVATE_KEY`,
never a repository secret. Deployments are allowed from `main` only. A dispatched
seal proceeds without a separate approval click. The key is supplied only to the
feed-signing step, after the app and archive have been built without it. `scripts/update-feed.json` contains the
public key and HTTPS feed URL. Never put the private key in command arguments,
tracked files, PR workflows or logs. Signing helpers pass it directly over stdin.
`python3 scripts/update-feed.py verify` verifies a candidate using its archive,
feed, committed release metadata and public key; no private key or Keychain access
is required. Its trust-root check reads the plist inside the signed archive.

Every release uses a long UTC coordinate. Reservation rejects same-second,
older, and already-used coordinates. Packaging never overwrites an archive or
release-set manifest. A changed release artifact requires a later reservation;
an identical artifact is reused by its verified digest, not silently rebuilt.
Publish the ZIP, SHA-256 file, signed `appcast.xml` and release-set JSON together, with the metadata
block at the end of the GitHub release body. Before creating a draft, start with
the release notes in a fresh plain text file. Set its path below.

```sh
notes=release-notes.txt
printf '\n\n' >> "$notes"
python3 scripts/release-policy.py metadata >> "$notes"
python3 scripts/release-policy.py check-notes "$notes"
```

Use the checked file with
`gh release create --notes-file` and check the draft body again before publishing.

For rollback, download the previous published ZIP and immutable release-set
manifest, verify its SHA-256 and signature, preserve the current installation,
and install **those exact archived bytes**. Record the deployment and digest;
do not rename a historical release or decrement the version source. Legacy
rollback archives retain their original `CFBundleShortVersionString`.

The app now uses the macOS identity `at.markusbarta.nuncid`. On first launch it
backs up and imports the previous packaged app’s preferences, preserving your
shortcuts, pinned positions, appearance, zoom and detection settings. macOS may
require a new Screen Recording grant; use **Grant Screen Recording…** in the
menu. Settings open only on request through one populated window; no empty
settings window is restored at startup. See the [migration and rollback record](docs/nuncid-rename-2026-08-30.md).

The capture script opens DEBUG-only visual probes long enough to save the current pinned card, Detection, Appearance, and light/dark Version History. The compositor reads `VERSION` and rebuilds the README hero, feature gallery, and social preview from those same-version captures plus the checked-in scan-field artwork. Historical GLINT captures and the [0.3.0 visual comparison](docs/compare-0.3.0.html) remain unchanged so the release record stays truthful. The [rename decision and migration record](docs/nuncid-rename-2026-08-30.md) documents the collision screen and compatibility choices.

Developer ID distribution is opt-in and requires credentials already stored in your macOS keychain. Apple requires Developer ID, hardened runtime, a secure timestamp, notarization, and a stapled ticket for the trusted distribution path; see [Apple’s notarization guidance](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

The current protected workflow produces ad-hoc signed apps with Ed25519-signed
updates. It has no Apple signing/notarization credentials configured and does not
produce notarized releases. Enabling that path requires separate credential
authorization and release-workflow configuration.

```sh
NUNCID_SIGNING_IDENTITY='Developer ID Application: Example (TEAMID)' \
./scripts/package-app.sh release
# Archive/feed signing remains in the protected release workflow.
```

Without those variables, packaging remains deliberately local/ad-hoc and verification says so. PR CI uses that credential-free app-signing path. Release candidates additionally require the separate Ed25519 update-signing key; that does not imply Apple notarization. CI never publishes a GitHub Release. Complete Swift strict-concurrency checking is reserved for the Swift 6 migration; 1.0 remains in Swift 5 language mode and treats all warnings in its supported build mode as errors.

## Project map

```text
Sources/Nuncid/              App, OCR, parsing, resolution, shortcuts, and UI
Sources/Nuncid/Resources/    Packaged visual assets
Fixtures/                    Deterministic hover/OCR test material
docs/screenshots/            Raw product captures and rendered marketing images
scripts/test.sh              Build, self-tests, and versioning regression checks
scripts/check-release-consistency.sh
                             README, changelog, history, and visual version parity
scripts/capture-release-shots.sh
                             Reproducible raw Settings, card, and history captures
scripts/package-app.sh       Release build, app bundle, metadata, and local signing
scripts/package-release.sh   Signed app plus versioned release archive
scripts/verify-release.sh    Signature, archive, metadata, and portable smoke checks
scripts/bump-version.sh      UTC calendar reservation and changelog update
scripts/release-policy.py    Metadata validation, macOS mapping and release sets
scripts/render-marketing-shots.swift
                             Reproducible GitHub image compositor
```

Nuncid is deliberately small, local-first, and read-only. Those are product constraints, not missing features.

## License

Nuncid is open-source software licensed under the [GNU Affero General Public License v3.0](LICENSE). The complete terms are included in the repository and inside every packaged app.

Copyright © 2026 Markus Barta.
