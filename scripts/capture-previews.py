"""Capture synthetic Nuncid previews on a disposable macOS Actions runner."""

from pathlib import Path
import json
import os
import sys
import struct
import subprocess
import tempfile
import time

binary = Path(".build/debug/Nuncid").resolve()
output = Path.cwd() / "settings-previews"


def preview(name, *args, browse=None):
    # Exercise the original navigation and motion fixtures in Browse.
    # New single-ticket fixtures use the real fresh-install default.
    if browse is None:
        browse = "--overlay-probe" in args or "--overlay-layout-probe" in args
    if browse:
        args = ("-popup.browseResults", "YES", *args)
    target = output / f"{name}.png"
    if target.exists():
        raise SystemExit(f"Duplicate preview: {name}")
    home = tempfile.mkdtemp(prefix="preview-home-")
    isolated = {"HOME": home, "CFFIXED_USER_HOME": home, "PATH": "/usr/bin:/bin"}
    paths = [target, Path(home) / "Nuncid.app"] if "--permission-capture-probe" in args else [target]
    with subprocess.Popen([binary, *args, *paths], env=isolated,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as app:
        try:
            deadline = time.monotonic() + 10
            while not target.is_file() and app.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            if not target.is_file() or not target.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
                if "--overlay-reopen-probe" in args and app.poll() == 3:
                    raise SystemExit(f"Wide window or header failed the reopen check for {name}")
                raise SystemExit(f"Missing preview for {name} (process status {app.poll()})")
        finally:
            if app.poll() is None:
                app.terminate()


def settings():
    for mode in ("light", "dark"):
        flags = ["--privacy-dark-probe"] if mode == "dark" else []
        preview(f"about-{mode}", *flags, "--about-capture-probe")
        for state in ("armed", "missing", "stale", "restart", "updates"):
            preview(f"feedback-{state}-{mode}", *flags, f"--feedback-{state}", "--menu-scan-feedback-capture-probe")
        preview(f"setup-{mode}", *flags, "--permission-capture-probe")
        preview(f"setup-stale-{mode}", *flags, "--permission-stale-probe", "--permission-capture-probe")
        for label, extra in [("setup", []), ("setup-stale", ["--permission-stale-probe"]),
                             ("helper", ["--permission-helper-probe"]),
                             ("helper-stale", ["--permission-helper-probe", "--permission-stale-probe"])]:
            preview(f"{label}-update-{mode}", *flags, *extra, "--setup-update-probe", "--permission-capture-probe")
        preview(f"helper-stale-{mode}", *flags, "--permission-stale-probe", "--permission-helper-probe", "--permission-capture-probe")
    for pane in ("detection", "markers", "pinned", "appearance", "trackers", "updates", "privacy", "developer"):
        for mode in ("light", "dark"):
            args = [] if pane == "detection" else [f"--settings-{pane}-probe"]
            if mode == "dark":
                args.append("--settings-dark-probe")
            preview(f"{pane}-{mode}", *args, "--settings-capture-probe")
            if pane in ("pinned", "appearance", "detection"):
                preview(f"{pane}-browse-{mode}", *args, "--settings-capture-probe", browse=True)
            if pane == "updates":
                preview(f"updates-rejected-{mode}", *args, "--settings-rejected-update-probe", "--settings-capture-probe")
            if pane == "detection":
                for name, extra in [("available", ["--permission-ready-probe", "--settings-no-shortcut-probe"]),
                                    ("conflict", ["--permission-ready-probe", "--settings-conflict-probe"]),
                                    ("on", ["--permission-ready-probe", "--settings-detecting-probe"]),
                                    ("paused", ["--permission-stale-probe", "--settings-detecting-probe"])]:
                    preview(f"detection-{name}-{mode}", *args, *extra, "--settings-capture-probe")
            if pane == "privacy":
                preview(f"privacy-stale-{mode}", *args, "--permission-stale-probe", "--settings-capture-probe")
                preview(f"privacy-update-{mode}", *args, "--permission-stale-probe",
                        "--permission-restart-probe", "--setup-update-probe", "--settings-capture-probe")
                preview(f"privacy-stale-restart-idle-{mode}", *args, "--permission-stale-probe",
                        "--permission-restart-probe", "--settings-capture-probe")
                preview(f"privacy-stale-restart-{mode}", *args, "--permission-stale-probe",
                        "--permission-restart-probe", "--permission-error-probe", "--settings-capture-probe")
                unconfirmed = [*args, "--permission-unconfirmed-probe"]
                preview(f"privacy-unconfirmed-{mode}", *unconfirmed, "--settings-capture-probe")
                preview(f"privacy-restart-{mode}", *unconfirmed, "--permission-restart-probe", "--settings-capture-probe")
                preview(f"privacy-restart-verified-{mode}", *unconfirmed, "--permission-restart-probe",
                        "--permission-verified-probe", "--settings-capture-probe")
                preview(f"privacy-ready-{mode}", *args, "--permission-ready-probe", "--settings-capture-probe")
                for state in ("unconfirmed", "ready", "stale"):
                    preview(f"privacy-{state}-verified-{mode}", *args, f"--permission-{state}-probe",
                            "--permission-verified-probe", "--settings-capture-probe")
            if pane in ("privacy", "trackers"):
                for state in (("pending", "success", "failure") if pane == "privacy" else ("failure",)):
                    preview(f"{pane}-{state}-{mode}", *args, f"--forget-{state}-probe", "--settings-capture-probe")
            if pane == "trackers":
                preview(f"trackers-shared-{mode}", *args, "--shared-address-probe", "--settings-capture-probe")
                preview(f"trackers-new-{mode}", *args, "--shared-address-probe", "--new-profile-probe",
                        "--settings-capture-probe")
            if pane == "developer":
                preview(f"developer-enabled-{mode}", *args, "-developer.enabled", "YES", "--settings-capture-probe")
    for zoom in ("30", "100"):
        preview(f"typed-key-{zoom}", "--overlay-probe", "--overlay-typed-key-probe",
                "--overlay-minimum-stress-probe", "--overlay-zoom-probe", zoom, "--overlay-capture-probe")
    preview("typed-key-off-30", "--overlay-probe", "--overlay-typed-key-probe", "--overlay-detection-off-probe",
            "--overlay-minimum-stress-probe", "--overlay-zoom-probe", "30", "--overlay-capture-probe")
    preview("tracker-choice-30", "--overlay-probe", "--overlay-tracker-choice-probe",
            "--overlay-zoom-probe", "30", "--overlay-capture-probe")
    for zoom in ("30", "100"):
        preview(f"tracker-change-{zoom}", "--overlay-probe", "--overlay-tracker-choice-probe",
                "--overlay-changed-owner-probe", "--overlay-zoom-probe", zoom, "--overlay-capture-probe")


def check_source(name, frames):
    if "resultKey" in frames:
        x, y, w, h = frames["source"]
        px, py, pw, ph = frames["primary"]
        state, _, status_width, _ = frames["resultState"]
        if (w < 24 or h < 18.5 or x < max(px, state + status_width) - 0.5 or y < py - 0.5
                or x + w > px + pw + 0.5 or y + h > py + ph + 0.5):
            raise SystemExit(f"Overlapping, clipped or shrunken source control in {name}")

def layout(name, zoom, *args, browse=True, preset=False):
    size = [] if preset else ["--overlay-minimum-stress-probe"]
    preview(name, "--overlay-probe", "--overlay-layout-probe", *size,
            "--overlay-zoom-probe", zoom, *args, "--overlay-capture-probe", browse=browse)
    frames = json.loads((output / f"{name}.json").read_text())
    print(f"Card frames {name} {frames}")
    check_source(name, frames)
    return frames

def compare(before, after, controls):
    for name in controls:
        a, b = before[name], after[name]
        if min(*a[2:], *b[2:]) <= 0 or max(abs(x - y) for x, y in zip(a, b)) > 0.5:
            raise SystemExit(f"{name} moved: {a} -> {b}")

def check_choice(name, frames, zoom, digits):
    width, height = (300, 130) if zoom == "30" else (420, 260)
    for item in ("choiceCue", "choiceKey", "choiceCancel", "option0"):
        x, y, w, h = frames[item]
        if x < 0 or y < 57.5 or w <= 0 or h < 10 or x + w > width + 0.5 or y + h > height + 0.5:
            raise SystemExit(f"Clipped {item} in {name}: {frames}")
    _, start, _, visible = frames["choiceList"]
    last = "option2" if zoom == "100" and name.startswith("tracker-choice-") else "option0"
    _, top, _, size = frames[last]
    if frames["option0"][1] < start - 0.5 or top + size > start + visible + 0.5:
        raise SystemExit(f"Clipped {last} in {name}: {frames}")
    x, y, w, h = frames["choiceKey"]
    left, top, cw, ch = frames["choiceCancel"]
    cx, cy, cue, line = frames["choiceCue"]
    _, row, _, button = frames["option0"]
    if (w < (13 + digits) * 5.7 or max(x + w, cx + cue) > left - 3 or cw < 44 or ch < 16
            or cy + line > y + 0.5 or max(y + h, top + ch) > row or button < 29.5):
        raise SystemExit(f"Overlapping or undersized tracker controls in {name}: {frames}")

def check_tracker_name(name, frames, index, zoom):
    sx, sy, sw, sh = frames["choiceList"]
    x, y, w, h = frames[f"option{index}"]
    tx, ty, tw, th = frames["selectedTrackerName" if index == 2 else "trackerName0"]
    min_width, min_height = (210, 25) if zoom == "30" else (250, 29)
    if (y < sy - 0.5 or y + h > sy + sh + 0.5 or x < sx - 0.5 or x + w > sx + sw + 0.5
            or tx < x or ty < y - 0.5 or tx + tw > x + w - 16 or ty + th > y + h + 0.5
            or tw < min_width or th < min_height):
        raise SystemExit(f"Clipped or shrunken tracker name in {name}: {frames}")

def check_status(name, frames, zoom, busy=False):
    width, bottom = (300, 130) if zoom == "30" else (420, 260)
    if "guidance" in frames:
        bottom = frames["guidance"][1]
    x, y, w, h = frames["status"]
    if h < 14 or w <= 0 or y < 57.5 or y + h > bottom + 0.5 or x < 0 or x + w > width + 0.5:
        raise SystemExit(f"Unreadable status in {name}: {frames}")
    if ("working" in frames) != busy:
        raise SystemExit(f"Wrong progress state in {name}: {frames}")
    if not busy and abs(x + w / 2 - width / 2) > 1:
        raise SystemExit(f"Off-center status in {name}: {frames}")
    if "statusHint" in frames:
        _, top, _, height = frames["statusHint"]
        if top < y + h or top + height > bottom + 0.5 or height < 12:
            raise SystemExit(f"Clipped status hint in {name}: {frames}")


def cards(zoom):
    empty = layout(f"empty-{zoom}", zoom, "--overlay-empty-probe")
    check_status("empty", empty, zoom)
    for mode in ("light", "dark"):
        flags = ["--overlay-layout-dark-probe"] if mode == "dark" else []
        name = f"single-ticket-{mode}-{zoom}"
        card = layout(name, zoom, *flags, browse=False)
        if not {"primary", "resultKey", "resultState", "source", "navigation", "pin", "zoom"} <= card.keys():
            raise SystemExit(f"Missing primary ticket or controls in {name}")
        if any(k in ("PREVIOUS", "NEXT") or k.startswith("neighbor") for k in card):
            raise SystemExit(f"Neighbor leaked into {name}")
        if card["navigation"][2] >= empty["navigation"][2]:
            raise SystemExit(f"Result buttons remained in {name}")
        if zoom == "30":
            x, y, w, h = card["summaryTitle"]
            px, py, pw, ph = card["primary"]
            above = max(card[k][1] + card[k][3] for k in ("resultKey", "resultState", "source"))
            if h < 29 or y < above - 0.5 or y + h > py + ph + 0.5 or x < px - 0.5 or x + w > px + pw + 0.5:
                raise SystemExit(f"Two full title lines do not fit below the controls in {name}")
            # Exercise the default dimensions as well as the custom card.
            # At 50% the second line would straddle a bottom banner.
            def single(label, percent, *extra):
                detail = [] if percent == "60" else ["--overlay-mixed-detail-probe"]
                return layout(f"single-{label}-{mode}-{percent}", percent, *flags,
                              "--overlay-compare-titles-probe", *detail,
                              "--overlay-guidance-probe", *extra, browse=False, preset=True)

            # Worst preset for the source link. Keep every action fixed
            # while the banner background clears the bottom of the link.
            for contrast in ("normal", "high"):
                appearance = ["--overlay-contrast-probe"] if contrast == "high" else []
                def compact(label, *extra):
                    return layout(f"banner-{contrast}-{label}-{mode}", zoom, *flags, *appearance,
                                  "-presentation.width", "compact", "-presentation.textSize", "small",
                                  "-presentation.density", "detailed", "--overlay-single-probe",
                                  "--overlay-guidance-probe", *extra, browse=False, preset=True)
                plain = compact("plain")
                guide = compact("guidance", "--overlay-invalid-entry-probe")
                pending = compact("retry", "--overlay-pending-retry-probe")
                for sample in (plain, guide, pending):
                    if ("increasedStatus" in sample) != (contrast == "high"):
                        raise SystemExit(f"Status pill did not receive {contrast} contrast in {mode}")
                for shown in (guide, pending):
                    compare(plain, shown, ("source", "resultKey", "resultState", "navigation", "close", "pin", "zoom"))
                    if "bannerDivider" in shown:
                        raise SystemExit("Divider crosses the compact heading")
                compare({"guidanceDismiss": [264, 100, 24, 24]}, guide, ("guidanceDismiss",))
                bottom = max(guide[k][1] + guide[k][3] for k in ("source", "resultKey", "resultState"))
                if (guide["guidance"] != [0, 96, 300, 34] or bottom <= 101
                        or guide["guidanceFill"] != [0, 102, 300, 28] or bottom > 102.5
                        or abs(pending["retry"][0] + pending["retry"][2] / 2 - 150) > 0.5
                        or abs(pending["retry"][1] - 103) > 0.5
                        or abs(pending["retry"][3] - 26) > 0.5
                        or pending["retry"][1] - bottom < 1):
                    raise SystemExit(f"Banner covers a heading or moved at {contrast} contrast in {mode}: {guide}")

            half = single("default", "50")
            minimum = single("default", "30")
            short = single("short", "70", "--overlay-short-title-probe")
            wrapped = single("wrapped", "60")
            for plain in (minimum, half):
                _, top, _, h = plain["summaryTitle"]
                _, y, _, height = plain["primary"]
                if h < 29 or top + h > y + height - 1.5 or not 72 <= height < 105:
                    raise SystemExit(f"Default Single ticket clipped the title in {mode}: {plain}")
            for banner, flag in (("guidance", "--overlay-invalid-entry-probe"),
                                 ("retry", "--overlay-pending-retry-probe")):
                shown = single(banner, "50", flag)
                compare(half, shown, ("source", "resultKey", "resultState", "pin", "zoom"))
                if "bannerDivider" not in shown:
                    raise SystemExit(f"Missing divider on the clear {banner} at 50% in {mode}")
                _, top, _, h = shown["summaryTitle"]
                edge = min(shown[banner][1], shown["summary"][1] + shown["summary"][3] - 34)
                if h < 14 or top + h > edge + 0.5:
                    raise SystemExit(f"{banner} overlaps Single ticket in {mode}: {shown}")
                # Preserve one and two complete lines at the banner edge.
                for plain, snug, lines in (
                    (short, single(f"short-{banner}", "70", "--overlay-short-title-probe", flag), 1),
                    (wrapped, single(f"wrapped-{banner}", "60", flag), 2),
                ):
                    compare(plain, snug, ("source", "resultKey", "resultState", "pin", "zoom", "summaryTitle"))
                    _, top, _, h = snug["summaryTitle"]
                    edge = min(snug[banner][1], snug["summary"][1] + snug["summary"][3] - 34)
                    if h < 15 * lines - 1 or not -0.5 <= edge - top - h <= 2:
                        raise SystemExit(f"{lines} lines failed at the {banner} edge in {mode}: {snug}")
                tight = single(banner, "30", flag)
                compare(minimum, tight, ("source", "resultKey", "resultState", "pin", "zoom"))
                edge = min(tight[banner][1], tight["summary"][1] + tight["summary"][3] - 34)
                if "summaryTitle" in tight or tight["source"][1] + tight["source"][3] > edge + 0.5:
                    raise SystemExit(f"{banner} overlaps the minimum card in {mode}: {tight}")
        if zoom == "100" and (card["primary"][2] < 380 or card["source"][2] < 44):
            raise SystemExit(f"Single ticket left spare width or shrank the source target in {name}")
        name = f"manual-lookup-{mode}-{zoom}"
        preview(name, "--overlay-layout-probe", "--overlay-minimum-stress-probe",
                "--overlay-zoom-probe", zoom, *flags, "--manual-lookup-capture-probe")
        manual = json.loads((output / f"{name}.json").read_text())
        check_status(name, manual, zoom)
        compare(empty, manual, ("close", "navigation", "pin", "zoom"))
        name = f"saved-project-{mode}-{zoom}"
        preview(name, "--overlay-layout-probe", "--overlay-minimum-stress-probe",
                "--overlay-zoom-probe", zoom, *flags, "-pinnedProject", "WWWWWWWWWWWW", "--manual-lookup-capture-probe")
        saved = json.loads((output / f"{name}.json").read_text())
        check_status(name, saved, zoom)
        compare(manual, saved, ("close", "navigation", "pin", "zoom"))
        if any(abs(saved["status"][i] - manual["status"][i]) > 0.5 for i in (1, 3)):
            raise SystemExit(f"Saved project changed the prompt height or position in {name}")
        name = f"missing-project-{mode}-{zoom}"
        preview(name, "--overlay-layout-probe", "--overlay-minimum-stress-probe",
                "--overlay-zoom-probe", zoom, *flags, "--unscoped-number-probe", "--manual-lookup-capture-probe")
        missing = json.loads((output / f"{name}.json").read_text())
        check_status(name, missing, zoom)
        compare(manual, missing, ("close", "navigation", "pin", "zoom"))
        if "guidance" not in missing or "statusHint" in missing:
            raise SystemExit(f"Missing project prompt or duplicate hint in {name}")
        for state in ("unresolved", "applied", "checking", "miss", "unrouted"):
            name = f"screen-project-{state}-{mode}-{zoom}"
            args = ([f"--overlay-screen-{state}-probe"] if state in ("checking", "miss", "unrouted")
                    else ["--overlay-unresolved-tracker-probe"])
            if state == "applied":
                args.append("--overlay-applied-project-probe")
            sample = layout(name, zoom, *flags, *args, browse=False)
            check_status(name, sample, zoom, state == "checking")
            if ("guidance" in sample) != (state != "applied") or "retry" in sample:
                raise SystemExit(f"Wrong project prompt in {name}")
            if state != "applied" and "statusHint" in sample:
                raise SystemExit(f"Duplicate guidance in {name}")
        for action in ("confirm-project", "replaced-project", "tracker-choice", "changed-owner"):
            name = f"{action}-{mode}-{zoom}"
            args = [f"--overlay-{action}-probe", *flags]
            if action == "changed-owner":
                args.append("--overlay-tracker-choice-probe")
            sample = layout(name, zoom, *args)
            compare(empty, sample, ("close", "navigation", "pin", "zoom"))
            if action != "confirm-project":
                check_choice(name, sample, zoom, 9 if action == "replaced-project" else 19)
            if action == "tracker-choice":
                check_tracker_name(name, sample, 0, zoom)
                # Up from an empty selection reveals the last option.
                last = layout(f"last-tracker-{mode}-{zoom}", zoom, *args, "--overlay-choice-highlight-probe")
                reveal = (output / f"last-tracker-{mode}-{zoom}.reveal").read_text()
                print(f"Tracker reveal {mode}-{zoom}: {reveal}")
                compare(sample, last, ("choiceKey", "choiceCancel", "choiceList", "close", "navigation", "pin"))
                check_tracker_name(f"last-tracker-{mode}-{zoom}", last, 2, zoom)
                if reveal != "visible":
                    raise SystemExit(f"Last tracker was not fully visible within 250 ms in {mode}-{zoom}")
        for state in ("ready", "reading", "checking", "miss", "link-miss", "link-missing-paimos", "context", "typing", "guidance", "retry", "retry-wrap", "retry-long", "retrying", "missing-paimos", "missing-gh", "timed-out", "oversized", "confirm-host", "confirm-wrap", "confirm-long"):
            name = f"status-{state}-{mode}-{zoom}"
            flags = ["--overlay-status-probe", "miss" if state == "guidance" else state]
            if mode == "dark":
                flags.append("--overlay-layout-dark-probe")
            if state == "typing":
                flags.extend(["--overlay-typed-key-probe", "--overlay-detection-off-probe"])
            if state == "guidance":
                flags.extend(["--overlay-guidance-probe", "--overlay-invalid-entry-probe"])
            sample = layout(name, zoom, *flags)
            check_status(name, sample, zoom, state in ("reading", "checking", "retrying"))
            if state in ("retry", "retry-wrap", "retry-long", "retrying", "missing-paimos", "missing-gh", "timed-out", "oversized", "confirm-host", "confirm-wrap", "confirm-long"):
                left, top, width, height = sample["retry"]
                _, y, _, h = sample["status"]
                if (width < 44 or height < 18 or y + h > top + 0.5 or
                        top + height > (130 if zoom == "30" else 260) or "statusHint" in sample):
                    raise SystemExit(f"Retry overlaps status or clips in {name}: {sample}")
                if not state.startswith("confirm-"):
                    window_height = 130 if zoom == "30" else 260
                    if abs(window_height - top - height - 1) > 0.5 or abs(height - 26) > 0.5:
                        raise SystemExit(f"Retry left its fixed slot in {name}")
                if state != "retrying":
                    x, y, w, h = sample["retryTarget"]
                    if x < 0 or y < 57.5 or h < 12 or y + h > top or w < (155 if state in ("retry-wrap", "retry-long", "missing-gh", "confirm-host", "confirm-wrap", "confirm-long") else 235):
                        raise SystemExit(f"Retry destination clipped or too small in {name}")
                if state.startswith("confirm-"):
                    inline = state == "confirm-host" or zoom == "100"
                    if width < (130 if inline else 110) or left < 0 or left + width > (300 if zoom == "30" else 420):
                        raise SystemExit(f"GitHub confirmation clipped in {name}")
                    if inline != ("inlineAddress" in sample) or inline == ("reviewAddress" in sample):
                        raise SystemExit(f"Wrong GitHub destination action in {name}")
                    lines = {"confirm-host": 1, "confirm-wrap": 2, "confirm-long": 3}[state] if inline else 1
                    if h < lines * 13 or x < 10 or x + w > (290 if zoom == "30" else 410):
                        raise SystemExit(f"GitHub address clipped in {name}: {sample}")
                    if state in ("confirm-host", "confirm-long"):
                        # Check inferred PR and run suggestions in Single ticket
                        # against the same addresses in the manual Browse controls.
                        inferred = f"screen-{state}-{mode}-{zoom}"
                        choice = layout(inferred, zoom, *flags, "--inferred-repository-probe", browse=False)
                        check_status(inferred, choice, zoom)
                        address = "inlineAddress" if inline else "reviewAddress"
                        compare(sample, choice, ("retry", "retryTarget", address))
                    if state == "confirm-host":
                        host_button = sample["retry"]
                    elif abs(top - host_button[1]) > 0.5 or abs(left + width/2 - host_button[0] - host_button[2]/2) > 0.5:
                        raise SystemExit(f"GitHub button moved in {name}")
                elif state in ("retry-wrap", "retry-long"):
                    inline = state == "retry-wrap" and zoom == "100"
                    if inline != ("inlineAddress" in sample) or inline == ("reviewAddress" in sample):
                        raise SystemExit(f"Wrong retry destination action in {name}")
                    if x < 10 or x + w > (290 if zoom == "30" else 410) or h < (26 if inline else 13):
                        raise SystemExit(f"Retry address clipped in {name}")
                    base_x, base_y, base_w, base_h = before_retry["retry"]
                    if (width < (44 if inline else 110) or abs(top - base_y) > 0.5
                            or abs(height - base_h) > 0.5 or abs(left + width/2 - base_x - base_w/2) > 0.5):
                        raise SystemExit(f"Retry button moved in {name}")
                elif state == "retry":
                    if "inlineAddress" not in sample:
                        raise SystemExit(f"Ordinary retry needs an extra step in {name}")
                    before_retry = sample
                else:
                    compare(before_retry, sample, ("retry",))
            elif "retry" in sample:
                raise SystemExit(f"Unexpected manual retry in {name}")
            compare(empty, sample, ("close", "navigation", "pin", "zoom"))
            if (state == "guidance") != ("guidance" in sample):
                raise SystemExit(f"Wrong guidance state in {name}")
            if state == "ready" and "statusHint" not in sample:
                raise SystemExit(f"Missing entry hint in {name}")
    one = layout(f"single-{zoom}", zoom, "--overlay-first-probe")
    three = layout(f"neighbors-{zoom}", zoom)
    for other in (one, three):
        compare(empty, other, ("close", "navigation", "pin", "zoom"))
    compare(one, three, ("primary", "source"))
    for result in ("success", "failure"):
        args = ["--overlay-layout-dark-probe"] if result == "failure" else []
        receipt = layout(f"copy-{result}-{zoom}", zoom, f"--overlay-copy-{result}-probe", *args)
        compare(three, receipt, ("primary", "source", "close", "navigation", "pin", "zoom"))
        x, y, w, h = receipt["copyNotice"]
        px, py, pw, ph = receipt["primary"]
        if h < 15 or w < 40 or x < px - 0.5 or x + w > px + pw + 0.5 or y < py - 0.5 or y + h > py + ph + 0.5:
            raise SystemExit(f"Clipped or shrunken copy feedback at {zoom}%")
        if "summaryTitle" in receipt and y + h > receipt["summaryTitle"][1] + 0.5:
            raise SystemExit("Copy feedback covers the summary title")
    if not three["PREVIOUS"][1] < three["primary"][1] < three["NEXT"][1]:
        raise SystemExit(f"Neighbor order at {zoom}%: {three}")
    print(f"Stable controls at {zoom}% with zero, one and three results: {three}")
    layout(f"long-dark-{zoom}", zoom, "--overlay-layout-dark-probe", "--overlay-long-keys-probe")
    for mode in ("light", "dark"):
        flags = ["--overlay-layout-dark-probe"] if mode == "dark" else []
        for variant in ("case", "repo", "long"):
            name = f"source-{variant}-{mode}-{zoom}"
            args = ["--overlay-source-probe", variant, *flags]
            card = layout(name, zoom, *args)
            compare(three, card, ("close", "navigation", "pin", "zoom"))
            key, _, length, _ = card["resultKey"]
            state, _, size, _ = card["resultState"]
            x, _, width, _ = card["source"]
            px, _, pw, _ = card["primary"]
            if (key < px or key + length > state or state + size > x or x + width > px + pw + 0.5
                    or size < 6 or width < 24 or (variant == "long" and length < 186)):
                raise SystemExit(f"Overlapping source or clipped key in {name}: {card}")
            if variant == "long" and mode == "dark":
                feedback = layout(f"{name}-copy", zoom, "--overlay-copy-failure-probe", *args)
                compare(card, feedback, ("resultKey", "resultState", "source"))
                if feedback["copyNotice"][0] < state + size:
                    raise SystemExit(f"Copy feedback covers the state in {name}")
        github = layout(f"github-guidance-{mode}-{zoom}", zoom, "--overlay-github-guidance-probe", *flags)
        compare(three, github, ("close", "navigation", "pin", "zoom"))
        if github["guidance"][1] < github["source"][1] + github["source"][3] - 0.5:
            raise SystemExit("GitHub guidance covers the source")
        for name, value in (("zero", "0"), ("large", "9223372036854775808"), ("digits", "12٣"),
                            ("separator", "4,2"), ("key", None)):
            args = ["--overlay-invalid-key-probe"] if value is None else ["--overlay-number-probe", value]
            draft = layout(f"number-{name}-{mode}-{zoom}", zoom, *args, *flags)
            compare(three, draft, ("close", "navigation", "pin", "zoom", "primary", "source"))
            x, _, width, _ = draft["chip"]
            left, top, w, h = draft["numberHint"]
            if (x < 9.5 or width < 60 or x + width > left - 4 or w < 32 or h < 11 or
                    top < 29 or top + h > 55 or left + w > draft["zoom"][0] - 5 or "return" in draft):
                raise SystemExit(f"Clipped correction in {name} at {zoom}%: {draft}")
        loading = layout(f"loading-ticket-{mode}-{zoom}", zoom, "--overlay-pending-ticket-probe", *flags)
        compare(three, loading, ("close", "navigation", "pin", "zoom", "primary", "source"))
        x, _, width, _ = loading["chip"]
        left, top, w, h = loading["pendingTicket"]
        if (x < 9.5 or width < 60 or x + width > left - 4 or w < 28 or h < 11 or
                top < 29 or top + h > 55 or left + w > loading["zoom"][0] - 5 or "return" in loading):
            raise SystemExit(f"Clipped pending ticket at {zoom}%: {loading}")
        pending = layout(f"project-review-{mode}-{zoom}", zoom, "--overlay-header-review-probe", *flags)
        compare(three, pending, ("close", "navigation", "pin", "zoom", "primary", "source"))
        q, _, qw, _ = pending["chip"]
        p, _, pw, _ = pending["match"]
        k, top, kw, kh = pending["return"]
        if (q < 9.5 or qw < 28 or q + qw > p - 2 or pw < 84 or p + pw > k - 4 or
                kw < 17 or kh < 16 or top < 29 or top + kh > 55 or k + kw > pending["zoom"][0] - 5):
            raise SystemExit(f"Unclear project confirmation in {mode} at {zoom}%: {pending}")
        for query in ("context", "typo", "alias", "prefix"):
            sample = layout(f"project-{query}-{mode}-{zoom}", zoom, f"--overlay-header-{query}-probe", *flags)
            compare(three, sample, ("close", "navigation", "pin", "zoom", "primary", "source"))
            x, y, w, h = sample["match"]
            letters = {"typo": 12, "alias": 12, "context": 8, "prefix": 5}[query]
            if (x < 9.5 or x + w > sample["zoom"][0] - 5 or y < 29 or y + h > 55 or
                    w < letters * 6.5 + 9 or h < 17):
                raise SystemExit(f"Clipped project match in {query} at {zoom}%: {sample}")
            if query == "context":
                if "chip" in sample:
                    raise SystemExit("Exact project repeated")
            else:
                left, top, width, height = sample["chip"]
                floor = 12 if query == "prefix" else 28
                if left < 9.5 or width < floor or left + width > x - 10 or height < 11:
                    raise SystemExit(f"Unreadable project input in {query} at {zoom}%: {sample}")
        flags = ["--overlay-guidance-probe"]
        if mode == "dark":
            flags.append("--overlay-layout-dark-probe")
        valid = layout(f"confirmed-{mode}-{zoom}", zoom, *flags)
        invalid = layout(f"guidance-{mode}-{zoom}", zoom, *flags, "--overlay-invalid-entry-probe")
        compare(valid, invalid, ("chip", "navigation", "close", "pin", "zoom", "primary", "source"))
        if invalid["guidance"][1] < invalid["source"][1] + invalid["source"][3] - 0.5:
            raise SystemExit("Input guidance covers the ticket source")
        edge = invalid["guidance"][1]
        rows = ["PREVIOUS", "NEXT"]
        if "summary" in invalid:
            rows.append("summaryTitle")
        for row in rows:
            _, top, _, height = invalid[row]
            if top + 0.5 < edge < top + height - 0.5:
                raise SystemExit(f"Input guidance cuts through {row} in {mode} at {zoom}%: {invalid}")

    if zoom == "30":
        return

    # These comparisons need the 100% frames from this same screen.
    for mode in ("light", "dark"):
        flags = ["--overlay-layout-dark-probe"] if mode == "dark" else []
        rail = layout(f"source-rail-{mode}-100", "100", "--overlay-source-probe", "rail",
                      "--overlay-rail-probe", *flags)
        for position in (2, 3):
            x, _, width, _ = rail[f"neighborSource{position}"]
            left, _, size, _ = rail[f"neighborState{position}"]
            if width < 50 or x + width > left or size < 90 or left + size > 480:
                raise SystemExit(f"Neighbor source or status lost in {mode}: {rail}")
    threshold = layout("neighbors-90", "90")
    if "summary" not in threshold or "summary" in three:
        raise SystemExit("Expected the compact layout to switch between 90 and 100 percent")
    compare(three, threshold, ("close",))
    # The right-hand controls are anchored to the top right of the window.
    for control in ("pin", "navigation", "zoom"):
        threshold[control][0] += 420 - 378
    compare(three, threshold, ("pin", "navigation", "zoom"))
    # Compare the same Single ticket preset before and after the
    # display caps its width. Only the body below the header scales.
    def single_size(zoom):
        name = f"single-preset-{zoom}"
        preview(name, "--overlay-probe", "--overlay-layout-probe", "--overlay-stress-probe",
                "--overlay-zoom-probe", zoom, "--overlay-capture-probe", browse=False)
        frames = json.loads((output / f"{name}.json").read_text())
        print(f"Card frames {name} {frames}")
        width, height = struct.unpack(">II", (output / f"{name}.png").read_bytes()[16:24])
        return width, height, frames["primary"][2]

    width, height, body = single_size("100")
    wide, tall, enlarged_body = single_size("300")
    pixels_per_point = width / 590
    header = 58 * pixels_per_point
    scale = min(wide / width, (tall - header) / (height - header))
    if tall - header > (height - header) * wide / width + 2 * pixels_per_point:
        raise SystemExit("Single ticket reserved height beyond its fitted content")
    if abs(enlarged_body - body * scale) > 2:
        raise SystemExit("Single ticket lost content scale at high zoom")

    # Open on a long ticket, then select its shorter peer in the same window.
    # Compare action rectangles in screen pixels, including any panel movement.
    for kind, zoom in (("preset", "100"), ("custom", "100"), ("preset", "300"), ("custom", "300"),
                       ("short-custom", "200"), ("short-detail", "200"), ("tall-preset", "300"),
                       ("preset", "70"), ("custom", "90"), ("compact-standard", "100"), ("compact-large", "100"),
                       ("replace-title", "100"), ("replace-title", "300"), ("replace-wide", "110")):
        for browse in (False, True):
            mode = "browse" if browse else "single"
            pair = []
            header_tops = []
            replacing = kind.startswith("replace-")
            for title in (("short", "long") if replacing else ("long", "short")):
                name = f"title-{kind}-{zoom}-{mode}-{title}"
                flags = ["--overlay-compare-titles-probe"]
                if replacing:
                    flags.append("--overlay-replace-title-probe")
                    if kind == "replace-wide":
                        flags += ["-presentation.width", "wide", "--overlay-reopen-probe"]
                elif kind == "custom":
                    flags.append("--overlay-minimum-stress-probe")
                elif kind == "short-detail":
                    flags += ["--overlay-short-custom-probe", "--overlay-short-detail-probe"]
                elif kind == "preset" and zoom == "100":
                    flags.append("--overlay-repin-probe")
                elif kind in ("short-custom", "tall-preset", "compact-standard", "compact-large"):
                    flags.append(f"--overlay-{kind}-probe")
                mixed = browse and zoom in ("70", "90")
                if mixed:
                    flags.append("--overlay-mixed-detail-probe")
                if title == "short":
                    flags.append("--overlay-short-title-probe")
                preview(name, "--overlay-probe", "--overlay-layout-probe", "--overlay-zoom-probe",
                        zoom, *flags, "--overlay-capture-probe", browse=browse)
                frames = json.loads((output / f"{name}.json").read_text())
                print(f"Card frames {name} {frames}")
                check_source(name, frames)
                if mixed and "summary" not in frames:
                    raise SystemExit(f"Expected a Browse summary for {name}")
                start = frames["summaryTitle" if "summary" in frames else "resultTitle"][1]
                for field in ("resultKey", "resultState", "source"):
                    _, y, _, h = frames[field]
                    if y + h > start + 0.5:
                        raise SystemExit(f"{field} overlaps the title in {name}")
                left, top, width, _ = frames["panel"]
                pixels = struct.unpack(">I", (output / f"{name}.png").read_bytes()[16:20])[0]
                scale = pixels / width
                header_tops.append(top * scale)
                pair.append({key: [(left+x)*scale, (top-y)*scale, w*scale, h*scale]
                             for key, (x, y, w, h) in frames.items()})
            compare(*pair, ("close", "navigation", "pin", "zoom", "source"))
            if replacing:
                if pair[1]["resultTitle"][3] < 1.8 * pair[0]["resultTitle"][3]:
                    raise SystemExit(f"Replacement title did not wrap in {name}")
                if abs(header_tops[1] - header_tops[0]) > 0.5:
                    raise SystemExit(f"Replacement moved the header in {name}")
    layout("neighbors-300", "300")
    enlarged = layout("empty-300", "300", "--overlay-empty-probe")
    if enlarged["status"][3] <= empty["status"][3]:
        raise SystemExit("Magnifying the empty window should enlarge the status")
    preview("neighbors-normal", "--overlay-probe", "--overlay-layout-probe", "--overlay-capture-probe")
    for zoom in ("70", "80"):
        name = f"standard-{zoom}"
        preview(name, "--overlay-probe", "--overlay-layout-probe", "--overlay-zoom-probe", zoom,
                "--overlay-capture-probe")
        frames = json.loads((output / f"{name}.json").read_text())
        if ("summary" in frames) != (zoom == "70") or "primary" not in frames:
            raise SystemExit(f"Unexpected standard zoom layout at {zoom}%: {frames}")



def banner_grid(mode):
    controls = ("resultKey", "resultState", "source", "navigation", "pin", "close", "zoom")
    worst = "compact-small-detailed-short-30"
    with tempfile.TemporaryDirectory(prefix="banner-") as home:
        root = Path(home)
        flags = ["--privacy-dark-probe"] if mode == "dark" else []
        process = subprocess.run([binary, "--overlay-layout-probe", *flags, "--banner-grid-capture-probe", root],
                                 env={"HOME": home, "CFFIXED_USER_HOME": home, "PATH": "/usr/bin:/bin"},
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=115)
        if process.returncode:
            raise SystemExit(f"Banner measurement returned {process.returncode}")
        records = json.loads((root / "grid.json").read_bytes())
        for state in ("plain", "guidance", "retry"):
            (output / f"banner-grid-{mode}-{state}.png").write_bytes((root / f"{state}.png").read_bytes())
    risk = sum(row["risk"] > 0 for row in records)
    print("Banner population", mode, len(records), risk, max(row["risk"] for row in records))
    assert len({r["name"] for r in records}) == len(records) == 378 and risk == 63
    drift = 0
    title_edges = []
    dismiss_deltas = []
    retry_deltas = []
    gaps = []
    width_ref = records[0]["retry"]["retry"][2]
    all_boxes = []
    for row in records:
        plain = row["plain"]
        assert "summary" in plain and row["scale"] in (1, 2), row["name"]
        guide = row["guidance"]
        assert abs(guide["guidance"][1] - (row["height"] - 34)) * row["scale"] <= 0.5
        paint = guide["guidanceFill"][1]
        assert 0 <= paint - guide["guidance"][1] <= 6.5
        dx, dy, dw, dh = guide["guidanceDismiss"]
        gx, gy, gw, gh = guide["guidance"]
        rx, ry, rw, rh = row["retry"]["retry"]
        scale = row["scale"]
        dismiss_deltas.append(scale * max(abs(dx - (gx + gw - 36)), abs(dy - (gy + 4)), abs(dw - 24), abs(dh - 24)))
        retry_deltas.append(scale * max(abs(rx + rw/2 - (gx + gw/2)), abs(ry + rh - (gy + 33)), abs(rh - 26), abs(rw - width_ref)))
        for phase in ("active", "busy"):
            other = row[phase]["retry"]
            drift = max(drift, scale * max(abs(x-y) for x,y in zip((rx,ry,rw,rh), other)))
            assert drift <= 0.5, (row["name"], phase, drift)
        all_boxes.append((round(rw * scale), round(rh * scale)))
        edge = max(plain[key][1] + plain[key][3] for key in controls[:3])
        gaps.append((ry - edge) * scale)
        assert ry - edge >= 1 - 0.0001, (row["name"], ry, edge)
        for state in ("guidance", "retry"):
            shown = row[state]
            if "summaryTitle" in shown:
                _, top, _, h = shown["summaryTitle"]
                title_edges.append((top + h - gy) * scale)
            assert ("bannerDivider" in shown) == (row["risk"] <= 0), (state, row["name"])
            assert state in shown and "summary" in shown, (state, row["name"])
            for key in controls:
                distance = max(abs(a - b) for a, b in zip(plain[key], shown[key])) * row["scale"]
                drift = max(drift, distance)
                if distance > 0.5:
                    raise SystemExit(f"Unstable {key} {state} {row['name']} {distance}")
            if row["name"] == worst:
                print("Banner worst", mode, state, shown[state], shown["source"], row[state+"Loss"])
                assert row["risk"] > 5.63
    print("Banner worst", mode, "controls", len(dismiss_deltas), max(dismiss_deltas), max(retry_deltas),
          "titles", len(title_edges), "intrusion", max(title_edges))
    for row in records:
        x, y, w, h = row["retry"]["retry"]
        gx, gy, gw, gh = row["guidance"]["guidance"]
        print("Retry points", mode, row["name"], row["scale"], x, y, w, h,
              gx, gy, gw, gh, x + w/2 - (gx + gw/2), y + h - (gy + 33), w - width_ref, h - 26)
    print("Banner clearance", mode, "layouts", len(records), "gap", min(gaps), "boxes", *all_boxes[0],
          "disabled and active", len(records) * 2, "drift", drift)
    print("Banner stability", mode, len(records), drift, len(controls) * 2 * len(records))
    for state in ("guidance", "retry"):
        for key in controls[:3]:
            rows = {r["name"]: r[state+"Loss"][key] for r in records}
            assert min(loss[0] for loss in rows.values()) > 0, (key, state, "no ink")
            print("Banner pixels", mode, state, key,
                  "touched", sum(v[1] > 0 for v in rows.values()), "lost", sum(v[2] > 0 for v in rows.values()),
                  "strong", sum(v[3] > 0 for v in rows.values()), "max", max(v[3] for v in rows.values()),
                  "furthest", max(v[4] - v[5] for v in rows.values()), "raw", sum(v[6] for v in rows.values()))
            for name, loss in rows.items():
                if loss[1] > 0 or loss[6] > 0:
                    print("Banner delta", mode, state, key, name, *loss)

    controls_at_wide = [r for r in records if "widthControls" in r]
    assert len(controls_at_wide) == 18
    for row in controls_at_wide:
        rx, ry, rw, rh = row["retry"]["retry"]
        width = row["guidance"]["guidance"][2]
        print("Width actual", mode, row["name"], width, rx, ry, rw, rh)
        assert width == 490
        for key in ("raw", "left", "right"):
            w, x, y, b, h = row["widthControls"][key]
            print("Width control", mode, row["name"], key, w, x, y, b, h)
            assert abs(y - ry) <= 0.5 and abs(h - rh) <= 0.5
            if key == "raw":
                assert w == 700 * (70 / 100) and w < 490 and abs(b - 80) <= 0.5
            else:
                assert w == (489 if key == "left" else 491)
                assert abs(x + b/2 - w/2) <= 0.5 and abs(b - width_ref) <= 0.5
    assert max(dismiss_deltas + retry_deltas) <= 0.5
    assert len(set(all_boxes)) == 1
    assert all(r[state+"Loss"][k][1] == r[state+"Loss"][k][6] == 0 for r in records
               for state in ("guidance", "retry") for k in controls[:3]), "residual overlap"
def main(suite):
    if os.environ.get("GITHUB_ACTIONS") != "true":
        raise SystemExit("Use the manual Capture release visuals workflow on a hosted Mac.")
    output.mkdir()
    if suite in ("settings", "all"):
        try:
            settings()
        finally:
            banner_grid("light")
    if suite in ("cards-30", "all"):
        try:
            cards("30")
        finally:
            banner_grid("dark")
    if suite in ("cards-100", "all"):
        cards("100")
    counts = {"settings": 103, "cards-30": 152, "cards-100": 179}
    expected = sum(counts.values()) if suite == "all" else counts[suite]
    found = len(list(output.glob("*.png")))
    if found != expected:
        raise SystemExit(f"{suite}: expected {expected} previews, found {found}")
    print(f"{suite}: verified {found} previews")


if __name__ == "__main__":
    main(sys.argv[1])
