# Changelog

## [Unreleased]

## [261217084718.0.0] - 2026-12-17

- Check the repository before looking up a pull request or workflow run inferred from a command on screen. Complete GitHub links still work directly (NUNCID-327, NUNCID-323).
- Keep a tracker choice or a missed ticket on screen separate from a saved pin. Entering a number there no longer borrows an unrelated project from that pin (NUNCID-332, NUNCID-333).
- Scan lists of ticket keys faster by skipping duplicate work in the text parser (NUNCID-331).
- Show more of a wrapped title on small Single ticket cards and keep the source link clear of hints and Retry (NUNCID-328, NUNCID-334).
- Make the selected Settings page easier to read. In the tracker chooser, Return only confirms a visible selection (NUNCID-288, NUNCID-292).

## [261216115458.0.0] - 2026-12-16

- Find likely ticket keys faster in dense text. Nuncid skips distant rows before comparing their characters (NUNCID-320).
- Keep project suggestions in profile order when one tracker cannot refresh. Tied matches and the arrow keys stay in the same order (NUNCID-309).
- Use the available width on short Single ticket cards. At high zoom, remove unused height when a display limits the width. Keep controls steady as titles wrap (NUNCID-318, NUNCID-319).
- If every lookup for a screen reference confirms that the same local command is missing, show its name and how to retry. Partial results keep the usual message (NUNCID-311).

## [261216091922.0.0] - 2026-12-16

- Focus on one ticket with its key, source, status and title. Single ticket hides neighboring IDs and scores and turns off wheel navigation. Choose Browse in Settings → Pinned Card to bring them back. Upgrades keep Browse if you customized your wheel modifier or neighbor count (NUNCID-313).
- Point anywhere on a long ticket key, even at the last digit. Text under the pointer takes priority over the margin of a nearby result (NUNCID-314).
- Keep exact project keys ahead of longer matches. If a project disappears, adding a space to its key still requires Return before switching projects. Check the workspace before looking up a saved ticket when its old project name now points elsewhere (NUNCID-306, NUNCID-307, NUNCID-317).
- Skip repeated marker updates when nothing has moved and find exact matches faster in large project lists (NUNCID-297, NUNCID-308).
- Drag a small card by its header without catching a control (NUNCID-296).
- If saved tracker settings are unreadable, keep those trackers off until you repair the settings. Improve test diagnostics for a saved ticket after a missed lookup (NUNCID-301, NUNCID-305).

## [261215201122.0.0] - 2026-12-15

- When a project changes hands, pinned cards now ask before looking up a saved ticket in a different workspace. Older pins may need one confirmation after updating (NUNCID-293, NUNCID-298).
- Browse different matches for the same key and keep the selected workspace when results refresh. With one manual result, the wheel and result arrows leave your draft or pending request alone (NUNCID-281, NUNCID-295).
- After you erase the last digit, one Escape stops detection and keeps the pin. A modified Delete key no longer submits a shortened number. Retired shortcuts no longer act on queued presses (NUNCID-269, NUNCID-287, NUNCID-291).
- Open the menu from the keyboard. Improve contrast for status labels, ticket keys and drafts. Keep the source link easier to click on small cards (NUNCID-271, NUNCID-274, NUNCID-276, NUNCID-277).
- Paste a GitHub pull request review link to look up its pull request. Keep the Appearance example and copy feedback from opening a link (NUNCID-280, NUNCID-283, NUNCID-290).
- Place markers on the right occurrence of a number, skip covered text and discard screen samples when the display changes or the desktop locks. Keep live inspection windows private in debug builds (NUNCID-268, NUNCID-270, NUNCID-273, NUNCID-289).
- Apply changes to the parallel lookup limit as slots become available and load up to three project lists at once. Ignore queued developer update timers after disabling or replacing them (NUNCID-275, NUNCID-278, NUNCID-279).
- Reduce work when scanning dense screens, switching projects or grouping results. Reuse the full-resolution app icon to shrink the download (NUNCID-272, NUNCID-282, NUNCID-285, NUNCID-286, NUNCID-294).

## [261215160013.0.0] - 2026-12-15

- Fix a privacy risk in releases 42 through 45. A custom GitHub CLI host or enterprise-only sign-in could route github.com lookups to another host. Nuncid now targets github.com and asks for confirmation when the host is unclear (NUNCID-230, NUNCID-243).
- Open Settings to look up a ticket or control detection when the menu icon is hidden. Shortcuts stay inside the recorder while editing (NUNCID-212, NUNCID-219, NUNCID-242).
- Keep unfinished numbers on the card when switching windows. Escape cancels an ordinary ticket lookup marked with an hourglass and stops detection while preserving the pin. See the saved project, correct separators and review changed tracker choices before sending a number (NUNCID-214, NUNCID-223, NUNCID-226, NUNCID-238, NUNCID-259, NUNCID-264).
- Keep tracker names case-sensitive on cards and show the repository for verified GitHub links. Return reveals a hidden tracker selection before confirming it. Return or Enter with Shift, Command, Control or Option leaves a draft in place (NUNCID-252, NUNCID-254, NUNCID-255, NUNCID-266).
- Explain missing tools, timeouts, oversized replies and replies that failed validation. Retry shows the full destination or lets you review it first. Overlapping requests share more work (NUNCID-228, NUNCID-239, NUNCID-241, NUNCID-253, NUNCID-258, NUNCID-263).
- Warn before removing a profile or browser link, flag shared addresses and preserve settings on redundant edits (NUNCID-209, NUNCID-218, NUNCID-220, NUNCID-225).
- Stop queued screen reads when the desktop becomes unavailable, recheck tracker profiles before launching a Paimos command and clear fully expired snapshots (NUNCID-222, NUNCID-235, NUNCID-246).
- Keep setup separate from staged updates. Hide the helper once capture works, explain rejected updates and improve Settings feedback and contrast (NUNCID-233, NUNCID-234, NUNCID-237, NUNCID-240, NUNCID-244, NUNCID-245, NUNCID-249, NUNCID-250).
- Avoid GitHub sign-in checks until requested and disable optional GitHub CLI telemetry and update checks in Nuncid commands (NUNCID-231, NUNCID-232).
- Reduce work on dense screens, repeated project matches, long titles and descriptions, and quiet cards. Release cancelled reads sooner and leave source artwork out of the app bundle (NUNCID-204, NUNCID-210, NUNCID-221, NUNCID-224, NUNCID-227, NUNCID-229, NUNCID-236, NUNCID-247, NUNCID-251, NUNCID-256, NUNCID-260, NUNCID-262).
- Retire two unused debug commands that printed screen or ticket data. Packaged releases did not include these commands (NUNCID-265).

## [261215070856.0.0] - 2026-12-15

- With detection off, choose **Look Up a Ticket…** from the menu. Type a key or paste a link without starting a scan (NUNCID-188).
- Control-click the source on a result to copy its key or link. Adjust the card’s zoom with ⌘+, ⌘− and ⌘0 (NUNCID-190, NUNCID-192).
- See which tracker will receive a key. Holding Return or typing into a pending GitHub lookup cannot confirm a different destination (NUNCID-185, NUNCID-186, NUNCID-193).
- A ticket link stays on its own tracker when the same key appears elsewhere. For a plain key on screen, Nuncid can check several verified owners in parallel. Project discovery recovers sooner after a failed refresh (NUNCID-199, NUNCID-200, NUNCID-201, NUNCID-203).
- Nuncid rechecks where a queued lookup can go before sending a ticket key. If the owner changed while you were typing, confirm the new destination first (NUNCID-206).
- An empty card can use your saved project for a number. Without a saved project, such as just after Forget, Nuncid asks for one first. When there’s nothing to browse, scrolling and disabled arrows leave your draft intact (NUNCID-207, NUNCID-208).
- Read complete links beside punctuation and skip incomplete references or lookalike project letters (NUNCID-195, NUNCID-197).
- Detection pauses on lock or user switch. Scans skip Nuncid’s own controls more reliably and idle cards do less work (NUNCID-183, NUNCID-189, NUNCID-191, NUNCID-196, NUNCID-198).
- While waiting for Screen Recording access, Nuncid stops polling for a target. Earlier clicks and partial hovers no longer start a scan after a pause (NUNCID-211).
- Setup explains when Nuncid scans the screen. Paste reads the clipboard once per shortcut press, and Forget waits for the clear to finish (NUNCID-182, NUNCID-184, NUNCID-187).
- If an update finishes staging while the menu is open, a check or retry click cannot restart Nuncid (NUNCID-194).

## [261214224722.0.0] - 2026-12-14

- If several trackers could handle a key you type, Nuncid asks which one to use. It also checks the destination again if a tracker changes while you type (NUNCID-158, NUNCID-159, NUNCID-161, NUNCID-169, NUNCID-174, NUNCID-177).
- Review the full suggested key, even on a small card. Retry a failed lookup without retyping the key or leaving the card (NUNCID-163, NUNCID-170, NUNCID-171, NUNCID-175).
- Suggestions appear faster in large project lists. Scans spend less time waiting between lookups and avoid redrawing unchanged cards (NUNCID-132, NUNCID-137, NUNCID-144, NUNCID-145, NUNCID-164, NUNCID-168, NUNCID-176).
- Follow links near scan boundaries more reliably and see progress when the first scan takes longer (NUNCID-146, NUNCID-148, NUNCID-152).
- Manual entry no longer collects the foreground app or window title. Developer notes stay in memory only while enabled, and clearing them discards pending notes too (NUNCID-155, NUNCID-181).
- Reopen a running Nuncid from Spotlight or Finder to reach Settings. Manage tracker addresses, spot shortcut conflicts and see when the updater last checked (NUNCID-128, NUNCID-131, NUNCID-134, NUNCID-180).
- Restoring detection defaults preserves whether detection is on or off (NUNCID-178).

## [261214165723.0.0] - 2026-12-14

- Nuncid starts looking up familiar ticket keys while it checks which tracker knows a new project (NUNCID-117).
- Unchanged detection markers stay in place without requesting another redraw on every tick (NUNCID-118).
- When detection is off and the card is closed, Nuncid stops polling the pointer (NUNCID-120).
- Closing a card before the first scan now turns off the menu indicator and returns Escape to the foreground app (NUNCID-122).
- Removed the unused one-shot scanner. Menu and shortcut activation share the same persistent detection behavior (NUNCID-121).

## [261214160355.0.0] - 2026-12-14

- Nuncid scans near your pointer sooner when you move across a page, switch displays or scroll (NUNCID-116).
- Hover over a version for seconds and click to copy the full version. Navigation rows offer Copy Version in their context menus (NUNCID-110).
- This first INSPR-CalVer3 release requires a one-time download for earlier installations. See the README for verification and installation steps.

## [261011185725.0.0] - 2026-10-11

- Open tickets directly in AEON, keep several browser endpoints per tracker, and discover trackers concurrently (NUNCID-111).

## [260928194621.0.0] - 2026-09-28

- Show the saved pin shortcut on a new exploration card.

## [260928165459.0.0] - 2026-09-28

- Show the newer version beside the menu update status.

## [260928130837.0.0] - 2026-09-28

- Notice when Screen Recording does not carry over after an update.

## [260923071929.0.0] - 2026-09-23

- Add Developer mode for testing update intervals and local detection notes (NUNCID-107).

## [260922174705.0.0] - 2026-09-22

- Keep the inspection window steady, and choose how often update checks run (NUNCID-106).

## [260922161016.0.0] - 2026-09-22

- Resolve a pull request from its GitHub URL anywhere in the same window (NUNCID-105).

## [260919132529.0.0] - 2026-09-19

- Scan awake displays one by one, starting at the pointer, with correctly anchored markers and shared ticket lookups across displays (NUNCID-102).
- Show a small up-arrow on the menu-bar icon when a verified update is ready to install (NUNCID-103).

## [260919123400.0.0] - 2026-09-19

- Download signed updates quietly, control automatic downloads in Settings, and choose **Restart to Update** from the right-click menu once an update is verified (NUNCID-98).

## [260919094934.0.0] - 2026-09-19

- Discover your Paimos projects and move the popup freely (NUNCID-95)
- Discover project routing from configured Paimos instances, including new project keys such as HNET, with local authentication and additional profiles in Settings (NUNCID-95).
- Restore popup movement through an explicit header drag area (NUNCID-95).

## [260919093937.0.0] - 2026-09-19

**Unpublished validation candidate — retired.** Replaced before distribution to preserve case-sensitive profile names during project navigation. Its sealed archive is never reused for different bytes.

## [260911121955.0.0] - 2026-09-11

- Publish steady detection, guided permissions and calendar v2 (NUNCID-79)

## [260911105655.0.0] - 2026-09-11

- Guide Screen Recording setup with app drag-and-drop and restart (NUNCID-83)

## [260911103820.0.0] - 2026-09-11

- Open only the populated Nuncid settings window (NUNCID-78)

## [260911103102.0.0] - 2026-09-11

- Complete the Nuncid identity and preserve existing settings (NUNCID-78)

## [260911101807.0.0] - 2026-09-11

- Calendar v2 versions with consistent weighted system-color display

## [26.09.11.10.11.21] - 2026-09-11

- Steady detection in live terminals with optional source-window refresh

## [26.09.07.17.32.24] - 2026-09-07

- NUNCID-72: persistent detection toggle, one pin-aware inspection header, and remembered 30–300% screen-bounded zoom.

## [26.09.07.13.25.21] - 2026-09-07

- Use local context to distinguish issues, pull requests and workflow runs from numeric clutter; add top-only frame headroom and reserve strike-through for no-match results.

## [26.09.07.07.09.01] - 2026-09-07

- Simplify detection frames to three configurable color styles, with independent opacity and diagonal strike-through controls.

## [26.09.06.19.36.59] - 2026-09-06

- Explore screen references on demand, with subtle status badges, hover-prioritized lookups, and verified calendar-version packaging.

## [26.09.06.17.55.27] - 2026-09-06

**Unpublished validation candidate — retired.** Packaged self-tests still read the macOS compatibility version as the canonical identity. This coordinate will not be reused; no release was published or installed from it.

- Explore ticket IDs progressively, prioritize pending lookups, retry misses with Option + scroll, and adopt explicit calendar release identities.

## [1.2.3] - 2026-09-06

- Choose the target after clicking Nuncid instead of scanning numbers in the menu bar.

## [1.2.2] - 2026-09-06

- Let macOS render menu-bar icon contrast natively in light and dark appearances.

## [1.2.1] - 2026-09-06

- Prepare update checks for future calendar releases with explicit metadata and a safe legacy bridge.

## [1.2.0] - 2026-08-31

- Make left-click scan once, keep settings on right-click, and show installed/update status in the menu.

## [1.1.0] - 2026-08-30

- Keep the active lookup highlighted beside its source, with an optional pinned view for every detected ID.
- Follow result navigation with a persistent, capture-excluded marker that clears before source movement can make it stale.
- Add a concise pinned-card setting for showing all detected IDs with consistent readable spacing and hierarchy.
- Turn recognition into a polished one-time lock-on sweep and confirmation pulse, with a calm Reduce Motion alternative.

## [1.0.0] - 2026-08-30

- Route every new install through the current verified release and explain the real first-launch security path.
- Make packaged smoke tests independent of the source checkout and separate release-file parity into a deterministic check.
- Guard every pull request with macOS build, test, package, signature, and release-consistency checks.
- Refresh the GitHub hero, workflow, Settings, Version History, and social preview from the released 1.0 interface.
- Support credentialed Developer ID signing, notarization, and ticket stapling while keeping local ad-hoc builds explicit.

## [0.5.3] - 2026-08-30

- Restore the saved pinned card after app startup settles, so Nuncid returns safely and reliably to your workspace.

## [0.5.2] - 2026-08-30

- Make every row follow one continuous scroll direction, with a centered pinned header and direct close, project, and result controls.

## [0.5.1] - 2026-08-30

- Animate ticket keys and title lines smoothly between NEXT, the fixed card, and PREVIOUS without mid-flight wrapping or layout jumps.

## [0.5.0] - 2026-08-30

- Make the popup a calm spatial navigator with direct pinning, remembered resizing, source links, global wheel control, and F1–F20 shortcuts.

## [0.4.0] - 2026-08-30

- Meet Nuncid, the new migration-safe name for the same private macOS ticket-context companion.

## [0.3.3] - 2026-08-30

- Add a polished in-app Version History that explains each release in positive, human language.

## [0.3.2] - 2026-08-30

- Replace repeating activation with Off, Toggle Hover, and Press to Scan, plus clear menu bar hover state.

## [0.3.1] - 2026-08-29

- Publish GLINT under GNU AGPL v3.0 and refresh its public GitHub presentation.

## [0.3.0] - 2026-08-29

- Add anchored scan feedback, evidence-ranked ticket resolution, unified activation controls, and customizable ticket cards.

## [0.2.2] - 2026-08-29

- Redesign Settings into clear General, Shortcuts, and Privacy panes with polished native controls.

## [0.2.1] - 2026-08-28

- Harden pinned focus and add navigator state regression coverage

## [0.2.0] - 2026-08-28

- Detailed primary hover cards plus a movable pinned navigator with result/project wheel navigation and focused ticket entry.
- Configurable native global Inspect and Pin shortcuts, persistent working Settings, and dedicated GLINT menu-bar/app artwork.
- Automatic semantic-version packaging, signed app metadata, and a maintained release history.

## [0.1.0] - 2026-08-28

- Initial private macOS release with local OCR, read-only ppm/pma/GitHub lookup, and dwell, Option, or always-follow triggers.
