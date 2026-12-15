#!/usr/bin/env bash
# Runs inside extension_native_shell_test.sh's private D-Bus/XDG environment.
# Do not invoke this script against a live desktop session.
set -euo pipefail

readonly test_root="$1"
readonly uuid="$2"
readonly script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly backend_script="$script_dir/extension_native_shell_backend.mjs"
readonly fixture_script="$script_dir/extension_native_shell_fixture.mjs"
readonly shell_log="$test_root/gnome-shell.log"
readonly introspection_log="$test_root/gnome-shell-introspection.log"
shell_pid=''
backend_pid=''
fixture_pid=''
phase='startup'

print_diagnostics() {
    printf '\n--- GNOME Shell log (last 100 lines) ---\n' >&2
    tail -100 "$shell_log" >&2 || true
    printf '\n--- Shell D-Bus probe ---\n' >&2
    cat "$introspection_log" >&2 || true
    printf '\n--- Disposable fixture log ---\n' >&2
    tail -40 "$test_root/fixture.log" >&2 2>/dev/null || true
    printf '\n--- Disposable fixture readiness ---\n' >&2
    for diagnostic_file in fixture-events.txt fixture-focus.txt; do
        printf '%s: ' "$diagnostic_file" >&2
        cat "$test_root/$diagnostic_file" >&2 2>/dev/null || true
    done
    printf '\n--- Private Shell focus state ---\n' >&2
    shell_eval "import('resource:///org/gnome/shell/ui/main.js').then(Main => JSON.stringify({focus: global.display.focus_window?.get_title(), overview: Main.overview.visible, startingUp: Main.layoutManager._startingUp, windows: global.get_window_actors().map(actor => ({title: actor.meta_window?.get_title(), visible: actor.visible, mapped: actor.mapped, minimized: actor.meta_window?.minimized}))}))" >&2 2>/dev/null || true
}

cleanup() {
    if [[ -n "$fixture_pid" ]] && kill -0 "$fixture_pid" 2>/dev/null; then
        kill -TERM "$fixture_pid" 2>/dev/null || true
        wait "$fixture_pid" 2>/dev/null || true
    fi
    if [[ -n "$backend_pid" ]] && kill -0 "$backend_pid" 2>/dev/null; then
        kill -TERM "$backend_pid" 2>/dev/null || true
        wait "$backend_pid" 2>/dev/null || true
    fi
    if [[ -n "$shell_pid" ]] && kill -0 "$shell_pid" 2>/dev/null; then
        kill -TERM "$shell_pid" 2>/dev/null || true
        wait "$shell_pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT

fail() {
    printf 'FAIL [%s]: %s\n' "$phase" "$1" >&2
    print_diagnostics
    exit 1
}

shell_eval() {
    gdbus call --session \
        --dest org.gnome.Shell \
        --object-path /org/gnome/Shell \
        --method org.gnome.Shell.Eval "$1"
}

backend_state() {
    gdbus call --session \
        --dest com.itomek.LemonVox \
        --object-path /com/itomek/LemonVox \
        --method org.freedesktop.DBus.Properties.Get \
        com.itomek.LemonVox State
}

backend_result() {
    gdbus call --session \
        --dest com.itomek.LemonVox \
        --object-path /com/itomek/LemonVox \
        --method org.freedesktop.DBus.Properties.Get \
        com.itomek.LemonVox Result
}

wait_for_backend_state() {
    local expected="$1"
    local observed=''
    for _attempt in $(seq 1 100); do
        observed="$(backend_state 2>/dev/null || true)"
        if [[ "$observed" == *"'$expected'"* ]]; then
            return
        fi
        sleep 0.05
    done
    printf '%s\n' "$observed" >"$introspection_log"
    fail "synthetic backend did not reach $expected"
}

assert_backend_state() {
    local expected="$1"
    local observed=''
    observed="$(backend_state 2>/dev/null || true)"
    [[ "$observed" == *"'$expected'"* ]] || {
        printf '%s\n' "$observed" >"$introspection_log"
        fail "synthetic backend was not still $expected"
    }
}

wait_for_backend_result() {
    local expected="$1"
    local observed=''
    for _attempt in $(seq 1 100); do
        observed="$(backend_result 2>/dev/null || true)"
        if [[ "$observed" == *"'$expected'"* ]]; then
            return
        fi
        sleep 0.05
    done
    printf '%s\n' "$observed" >"$introspection_log"
    fail 'synthetic backend result did not reach the expected value'
}

assert_fixture_event() {
    local expected="$1"
    local observed=''
    if [[ -f "$fixture_events" ]]; then
        observed="$(<"$fixture_events")"
    fi
    [[ "$observed" == "$expected" ]] || {
        printf '%s\n' "$observed" >"$introspection_log"
        fail "GTK fixture received an unexpected key event (wanted $expected)"
    }
}

wait_for_fixture_focus() {
    local expected="$1"
    local observed=''
    for _attempt in $(seq 1 100); do
        if [[ -f "$fixture_focus" ]]; then
            observed="$(<"$fixture_focus")"
        else
            observed=''
        fi
        if [[ "$observed" == "$expected" ]]; then
            return
        fi
        sleep 0.05
    done
    printf '%s\n' "$observed" >"$introspection_log"
    fail "GTK target field did not become $expected"
}

assert_fixture_focus() {
    local expected="$1"
    local observed=''
    if [[ -f "$fixture_focus" ]]; then
        observed="$(<"$fixture_focus")"
    fi
    [[ "$observed" == "$expected" ]] || {
        printf '%s\n' "$observed" >"$introspection_log"
        fail "GTK target field was not still $expected"
    }
}

wait_for_fixture_text() {
    local expected="$1"
    local observed=''
    for _attempt in $(seq 1 100); do
        if [[ -f "$fixture_text" ]]; then
            observed="$(<"$fixture_text")"
        else
            observed=''
        fi
        if [[ "$observed" == "$expected" ]]; then
            return
        fi
        sleep 0.05
    done
    printf '%s\n' "$observed" >"$introspection_log"
    fail 'GTK target field did not receive the automatic paste'
}

wait_for_eval() {
    local script="$1"
    local expected="$2"
    local observed=''
    for _attempt in $(seq 1 100); do
        observed="$(shell_eval "$script" 2>/dev/null || true)"
        if [[ "$observed" == *"$expected"* ]]; then
            return
        fi
        sleep 0.05
    done
    printf '%s\n' "$observed" >"$introspection_log"
    fail "Shell Eval did not report $expected"
}

# Backend property reads can complete before the Shell proxy processes its
# PropertiesChanged notification. Wait for the consumer, including successful
# native key registration, before sending another key or disabling controls.
wait_for_extension_state() {
    local state="$1"
    local active="$2"
    wait_for_eval \
        "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const e = Main.extensionManager.lookup('$uuid').stateObj; const b = e?._bindings; return e?._client?.snapshot.state === '$state' && b?._active === $active && b._toggleInstalled && b._cancelInstalled === $active && !b._rebindSource ? 'extension-state-ready' : 'extension-state-pending'; })" \
        extension-state-ready
}

wait_for_fixture_event() {
    local expected="$1"
    local observed=''
    for _attempt in $(seq 1 100); do
        if [[ -f "$fixture_events" ]]; then
            observed="$(<"$fixture_events")"
        else
            observed=''
        fi
        if [[ "$observed" == "$expected" ]]; then
            return
        fi
        sleep 0.05
    done
    printf '%s\n' "$observed" >"$introspection_log"
    fail "GTK fixture did not receive $expected"
}

send_shortcut() {
    local modifiers="$1"
    local key="$2"
    local injected=''
    injected="$(shell_eval \
        "Promise.all([import('gi://Clutter'), import('gi://GLib')]).then(([{default: Clutter}, {default: GLib}]) => { const device = global.__lemonVoxTestVirtualKeyboard ??= Clutter.get_default_backend().get_default_seat().create_virtual_device(Clutter.InputDeviceType.KEYBOARD_DEVICE); return new Promise(resolve => GLib.idle_add(GLib.PRIORITY_DEFAULT, () => { let time = GLib.get_monotonic_time(); for (const keyval of [$modifiers]) device.notify_keyval(time++, keyval, Clutter.KeyState.PRESSED); device.notify_keyval(time++, $key, Clutter.KeyState.PRESSED); device.notify_keyval(time++, $key, Clutter.KeyState.RELEASED); for (const keyval of [$modifiers].reverse()) device.notify_keyval(time++, keyval, Clutter.KeyState.RELEASED); resolve('shortcut-injected'); return GLib.SOURCE_REMOVE; })); })")" || fail 'could not inject a virtual keyboard shortcut into private Shell'
    [[ "$injected" == *shortcut-injected* ]] || {
        printf '%s\n' "$injected" >"$introspection_log"
        fail 'private Shell did not accept virtual keyboard shortcut injection'
    }
}

prepare_virtual_keyboard() {
    local prepared=''
    prepared="$(shell_eval \
        "import('gi://Clutter').then(({default: Clutter}) => { global.__lemonVoxTestVirtualKeyboard ??= Clutter.get_default_backend().get_default_seat().create_virtual_device(Clutter.InputDeviceType.KEYBOARD_DEVICE); return global.__lemonVoxTestVirtualKeyboard ? 'virtual-keyboard-ready' : 'virtual-keyboard-missing'; })")" || fail 'could not create a private virtual keyboard'
    [[ "$prepared" == *virtual-keyboard-ready* ]] || {
        printf '%s\n' "$prepared" >"$introspection_log"
        fail 'private Shell did not create a virtual keyboard'
    }
}

capture_private_shell() {
    local name="$1"
    local target="$test_root/$name.png"
    local result=''
    result="$(gdbus call --session \
        --dest org.gnome.Shell.Screenshot \
        --object-path /org/gnome/Shell/Screenshot \
        --method org.gnome.Shell.Screenshot.Screenshot \
        false false "$target" 2>/dev/null || true)"
    if [[ "$result" != *true* || ! -s "$target" ]]; then
        [[ -z "${LEMONVOX_EVIDENCE_DIR:-}" ]] || fail "requested private Shell screenshot unavailable: $name"
        printf 'NOTE: private Shell screenshot unavailable for %s\n' "$name" >&2
        return
    fi
    if [[ -n "${LEMONVOX_EVIDENCE_DIR:-}" ]]; then
        [[ -d "$LEMONVOX_EVIDENCE_DIR" ]] || fail 'configured private screenshot evidence directory is absent'
        cp -- "$target" "$LEMONVOX_EVIDENCE_DIR/$name.png"
    fi
}

# --unsafe-mode applies to this fresh, headless process only. GNOME 46's
# DebugControl exposes HDR but not an UnsafeMode property, so this documented
# command-line gate is the safe way to inspect the private test compositor.
gnome-shell --wayland --wayland-display=wayland-0 --headless --no-x11 --virtual-monitor=1280x800 --unsafe-mode >"$shell_log" 2>&1 &
shell_pid="$!"

shell_ready=0
for _attempt in $(seq 1 100); do
    if gdbus call --session \
        --dest org.gnome.Shell \
        --object-path /org/gnome/Shell \
        --method org.gnome.Shell.Extensions.ListExtensions >"$introspection_log" 2>&1; then
        shell_ready=1
        break
    fi
    if ! kill -0 "$shell_pid" 2>/dev/null; then
        fail 'headless GNOME Shell exited before its extension interface was ready'
    fi
    sleep 0.1
done

[[ "$shell_ready" == 1 ]] || fail 'timed out waiting for the private headless Shell extension interface'
prepare_virtual_keyboard

backend_ready_file="$test_root/synthetic-backend-ready.txt"
gjs -m "$backend_script" "$backend_ready_file" >"$test_root/synthetic-backend.log" 2>&1 &
backend_pid="$!"
backend_ready=0
for _attempt in $(seq 1 100); do
    if [[ -f "$backend_ready_file" ]] && [[ "$(<"$backend_ready_file")" == 'ready' ]]; then
        backend_ready=1
        break
    fi
    if ! kill -0 "$backend_pid" 2>/dev/null; then
        cat "$test_root/synthetic-backend.log" >"$introspection_log" || true
        fail 'synthetic backend exited before claiming its private D-Bus name'
    fi
    sleep 0.05
done
[[ "$backend_ready" == 1 ]] || fail 'timed out waiting for synthetic backend D-Bus ownership'
wait_for_backend_state idle

info_before="$(gdbus call --session \
    --dest org.gnome.Shell \
    --object-path /org/gnome/Shell \
    --method org.gnome.Shell.Extensions.GetExtensionInfo "$uuid")" || fail 'GNOME Shell did not discover the staged extension'
[[ "$info_before" == *"'state': <2.0>"* || "$info_before" == *"'state': <6.0>"* ]] || {
    printf '%s\n' "$info_before" >"$introspection_log"
    fail 'staged extension was not inactive or initialized before enable'
}

enable_result="$(gdbus call --session \
    --dest org.gnome.Shell \
    --object-path /org/gnome/Shell \
    --method org.gnome.Shell.Extensions.EnableExtension "$uuid")" || fail 'GNOME Shell rejected extension enable'
[[ "$enable_result" == *true* ]] || {
    printf '%s\n' "$enable_result" >"$introspection_log"
    fail 'GNOME Shell reported extension enable failure'
}

active=0
for _attempt in $(seq 1 100); do
    info_active="$(gdbus call --session \
        --dest org.gnome.Shell \
        --object-path /org/gnome/Shell \
        --method org.gnome.Shell.Extensions.GetExtensionInfo "$uuid")" || true
    if [[ "$info_active" == *"'state': <1.0>"* ]]; then
        active=1
        break
    fi
    sleep 0.1
done
[[ "$active" == 1 ]] || {
    printf '%s\n' "$info_active" >"$introspection_log"
    fail 'extension did not become active'
}

wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => Main.extensionManager.lookup('$uuid').stateObj._client.snapshot.available ? 'backend-ready' : 'backend-pending')" \
    backend-ready

fixture_events="$test_root/fixture-events.txt"
fixture_focus="$test_root/fixture-focus.txt"
fixture_text="$test_root/fixture-text.txt"
fixture_activation="$test_root/fixture-activation.txt"
GDK_BACKEND=wayland WAYLAND_DISPLAY=wayland-0 \
    gjs -m "$fixture_script" "$fixture_events" "$fixture_focus" "$fixture_text" "$fixture_activation" >"$test_root/fixture.log" 2>&1 &
fixture_pid="$!"
wait_for_eval \
    "JSON.stringify(global.get_window_actors().map(actor => actor.meta_window?.get_title()))" \
    'LemonVox Native Fixture'
fixture_activation_result="$(shell_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const window = global.get_window_actors().map(actor => actor.meta_window).find(candidate => candidate?.get_title() === 'LemonVox Native Fixture'); if (!window) return 'fixture-missing'; Main.activateWindow(window, global.get_current_time()); return 'fixture-activation-requested'; })")" || fail 'could not request focus for disposable GTK fixture'
[[ "$fixture_activation_result" == *fixture-activation-requested* ]] || {
    printf '%s\n' "$fixture_activation_result" >"$introspection_log"
    fail 'Shell did not find the disposable GTK fixture window'
}
wait_for_eval \
    "global.display.focus_window?.get_title() === 'LemonVox Native Fixture' ? 'fixture-focused' : 'fixture-not-focused'" \
    fixture-focused
wait_for_fixture_focus focused
wait_for_fixture_event ready

# Eval is enabled by --unsafe-mode on this disposable compositor only. It is
# never requested from the logged-in Shell, and makes native actor/binding
# assertions possible without an X11 session or privileged input access.
eval_smoke="$(shell_eval '1 + 1')" || fail 'Shell Eval was unavailable on private headless Shell'
[[ "$eval_smoke" == *"2"* ]] || {
    printf '%s\n' "$eval_smoke" >"$introspection_log"
    fail 'private Shell Eval did not return the expected result'
}
eval_extension="$(shell_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => Main.extensionManager.lookup('$uuid').state)")" || fail 'private Shell Eval could not inspect the extension manager'
[[ "$eval_extension" == *"1"* ]] || {
    printf '%s\n' "$eval_extension" >"$introspection_log"
    fail 'private Shell Eval did not observe the extension as active'
}

phase='idle-key-passthrough'
wait_for_extension_state idle false

# First prove the virtual keyboard reaches the focused fixture, then prove an
# idle LemonVox instance does not claim its configured cancellation chord.
send_shortcut '' 'Clutter.KEY_Escape'
wait_for_fixture_event 'escape:1'
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_Escape'
wait_for_fixture_event 'escape:2'

phase='standalone-modifier-delivery-probe'
# Probe public compositor hooks while an external Wayland client owns focus.
# This is diagnostic evidence, not a modifier implementation: a stage observer
# that misses client keys cannot safely feed the shared standalone-tap policy.
shell_eval "import('gi://Clutter').then(({default: Clutter}) => { global.__lvSpecialModifierEvents = []; global.__lvSpecialModifierSignal = global.display.connect('modifiers-accelerator-activated', () => { global.__lvSpecialModifierEvents.push('activated'); return false; }); global.__lvModifierProbe = []; global.__lvModifierProbeSignal = global.stage.connect('captured-event', (_stage, event) => { if ([Clutter.EventType.KEY_PRESS, Clutter.EventType.KEY_RELEASE].includes(event.type())) global.__lvModifierProbe.push([event.type(), event.get_key_symbol()]); return Clutter.EVENT_PROPAGATE; }); return 'probe-installed'; })" >"$test_root/modifier-stage-probe.log"
for modifier in Alt_L Alt_R Control_L Control_R Shift_L Shift_R; do
    send_shortcut '' "Clutter.KEY_$modifier"
done
sleep 0.2
modifier_probe="$(shell_eval "JSON.stringify({focus: global.display.focus_window?.get_title(), events: global.__lvModifierProbe})")"
printf '%s\n' "$modifier_probe" >>"$test_root/modifier-stage-probe.log"
special_modifier_probe="$(shell_eval 'JSON.stringify(global.__lvSpecialModifierEvents)')"
printf '%s\n' "$special_modifier_probe" >"$test_root/modifier-special-probe.log"
shell_eval "global.display.disconnect(global.__lvSpecialModifierSignal); delete global.__lvSpecialModifierSignal; delete global.__lvSpecialModifierEvents; 'special-probe-removed'" >/dev/null
printf 'EVIDENCE: GNOME modifiers-accelerator-activated for ordinary modifiers: %s\n' "$special_modifier_probe"
shell_eval "global.stage.disconnect(global.__lvModifierProbeSignal); delete global.__lvModifierProbeSignal; delete global.__lvModifierProbe; 'probe-removed'" >/dev/null
[[ -f "$fixture_events.modifiers" ]] || fail 'modifier probe did not reach the external Wayland fixture'
for modifier in Alt_L Alt_R Control_L Control_R Shift_L Shift_R; do
    for action in press release; do
        [[ "$(<"$fixture_events.modifiers")" == *"$action:$modifier"* ]] || fail "modifier probe did not deliver $action:$modifier to external client"
    done
done
printf 'EVIDENCE: focused Wayland modifier delivery: %s\n' "$(<"$fixture_events.modifiers")"
printf 'EVIDENCE: GNOME stage captured-event modifier observer: %s\n' "$modifier_probe"
accelerator_probe="$(shell_eval "JSON.stringify(['Alt_L', 'Alt_R', 'Control_L', 'Control_R', 'Shift_L', 'Shift_R'].map(key => { const action = global.display.grab_accelerator(key, 0); if (action) global.display.ungrab_accelerator(action); return [key, action]; }))")"
printf '%s\n' "$accelerator_probe" >"$test_root/modifier-accelerator-probe.log"
printf 'EVIDENCE: GNOME bare modifier accelerator registration: %s\n' "$accelerator_probe"

# An accepted bare accelerator is not proof of release-only delivery. Record
# activation timing and preserve the focused client's ordinary Alt chord input.
shell_eval "Promise.all([import('gi://Meta'), import('gi://Shell'), import('resource:///org/gnome/shell/ui/main.js')]).then(([{default: Meta}, {default: Shell}, Main]) => { global.__lvBareEvents = []; global.__lvBareAction = global.display.grab_accelerator('Alt_L', 0); if (global.__lvBareAction) Main.wm.allowKeybinding(Meta.external_binding_name_for_action(global.__lvBareAction), Shell.ActionMode.NORMAL); global.__lvBareSignal = global.display.connect('accelerator-activated', (_display, action) => { if (action === global.__lvBareAction) global.__lvBareEvents.push(action); }); return global.__lvBareAction; })" >"$test_root/modifier-activation-probe.log"
shell_eval "import('gi://Clutter').then(({default: Clutter}) => { global.__lemonVoxTestVirtualKeyboard.notify_keyval(0, Clutter.KEY_Alt_L, Clutter.KeyState.PRESSED); return 'alt-pressed'; })" >>"$test_root/modifier-activation-probe.log"
sleep 0.1
shell_eval 'JSON.stringify(global.__lvBareEvents)' >>"$test_root/modifier-activation-probe.log"
shell_eval "import('gi://Clutter').then(({default: Clutter}) => { global.__lemonVoxTestVirtualKeyboard.notify_keyval(0, Clutter.KEY_Alt_L, Clutter.KeyState.RELEASED); return 'alt-released'; })" >>"$test_root/modifier-activation-probe.log"
sleep 0.1
shell_eval 'JSON.stringify(global.__lvBareEvents)' >>"$test_root/modifier-activation-probe.log"
send_shortcut 'Clutter.KEY_Alt_L' 'Clutter.KEY_a'
sleep 0.1
shell_eval 'JSON.stringify(global.__lvBareEvents)' >>"$test_root/modifier-activation-probe.log"
shell_eval "global.display.disconnect(global.__lvBareSignal); if (global.__lvBareAction) global.display.ungrab_accelerator(global.__lvBareAction); delete global.__lvBareSignal; delete global.__lvBareAction; delete global.__lvBareEvents; 'bare-probe-removed'" >/dev/null
shell_eval "Promise.all([import('gi://GObject'), import('gi://Clutter')]).then(([{default: GObject}, {default: Clutter}]) => JSON.stringify([['display', global.display], ['backend', global.backend], ['seat', Clutter.get_default_backend().get_default_seat()]].map(([name, object]) => ({name, signals: (() => { const result = []; for (let type = object.constructor.\$gtype; type; type = GObject.type_parent(type)) result.push(...GObject.signal_list_ids(type).map(id => GObject.signal_query(id).signal_name)); return result; })(), methods: (() => { const result = []; for (let prototype = Object.getPrototypeOf(object); prototype; prototype = Object.getPrototypeOf(prototype)) result.push(...Object.getOwnPropertyNames(prototype)); return result.filter(name => /key|event|device|seat|modifier|state/.test(name)); })()}))))" >"$test_root/modifier-api-probe.log"
! rg '^\(false,' "$test_root/modifier-api-probe.log" "$test_root/modifier-activation-probe.log" || fail 'modifier API probe failed'
printf 'EVIDENCE: GNOME bare Alt activation timing and chord: %s\n' "$(tr '\n' ' ' <"$test_root/modifier-activation-probe.log")"
assert_backend_state idle

phase='default-toggle'
# The default toggle is a compositor-native binding. It routes to the service,
# reveals the non-focusable native bar and does not take focus from the client.
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Alt_L' 'Clutter.KEY_space'
wait_for_backend_state recording
wait_for_extension_state recording true
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const bar = Main.extensionManager.lookup('$uuid').stateObj._bar; return bar.actor.visible && !bar.actor.can_focus && bar._microphone.visible && bar._waveform.visible && bar._waveform.get_n_children() === 5 && bar._divider.visible && bar._cancel.x > bar._stop.x && bar._cancel.y < bar._tile.y && !bar._label.visible && !bar._spinner.visible && bar._stop.visible && bar._stop.child.icon_name === 'media-playback-stop-symbolic' && bar._cancel.visible && !bar._copy.visible && !bar._settings.visible && global.display.focus_window?.get_title() === 'LemonVox Native Fixture' ? 'recording-bar-focus-preserved' : 'recording-bar-check-failed'; })" \
    recording-bar-focus-preserved
assert_fixture_focus focused
capture_private_shell gnome-shell-recording

# Capture processing using the same production extension and disposable backend.
# No microphone, model or inference service is involved.
gdbus call --session --dest com.itomek.LemonVox \
    --object-path /com/itomek/LemonVox --method com.itomek.LemonVox.Stop >/dev/null
wait_for_backend_state transcribing
wait_for_extension_state transcribing true
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const bar = Main.extensionManager.lookup('$uuid').stateObj._bar; return bar.actor.visible && bar._spinner.visible && bar._microphone.visible && !bar._waveform.visible && !bar._divider.visible && !bar._label.visible && !bar._stop.visible && bar._cancel.visible ? 'processing-spinner-visible' : 'processing-bar-check-failed'; })" \
    processing-spinner-visible
capture_private_shell gnome-shell-processing
gdbus call --session --dest com.itomek.LemonVox \
    --object-path /com/itomek/LemonVox --method com.itomek.LemonVox.Cancel >/dev/null
wait_for_backend_state idle
wait_for_extension_state idle false
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Alt_L' 'Clutter.KEY_space'
wait_for_backend_state recording
wait_for_extension_state recording true

# A bare Escape is still ordinary application input even while recording.
send_shortcut '' 'Clutter.KEY_Escape'
wait_for_fixture_event 'escape:3'
sleep 0.2
assert_backend_state recording

phase='active-cancel'
# The configured cancellation chord is active only during work: it cancels the
# synthetic backend and is withheld from the focused client.
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_Escape'
wait_for_backend_state idle
wait_for_extension_state idle false
assert_fixture_event 'escape:3'
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const bar = Main.extensionManager.lookup('$uuid').stateObj._bar; return !bar.actor.visible && global.display.focus_window?.get_title() === 'LemonVox Native Fixture' ? 'idle-bar-hidden-focus-preserved' : 'idle-bar-check-failed'; })" \
    idle-bar-hidden-focus-preserved
assert_fixture_focus focused

phase='error-recovery'
# A backend error stays actionable at idle: it displays Settings plus an X but
# does not reactivate the cancellation binding. SIGUSR1 is test-only plumbing
# on the disposable synthetic backend, not a production extension hook.
kill -USR1 "$backend_pid"
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const extension = Main.extensionManager.lookup('$uuid').stateObj; const bar = extension._bar; return bar.actor.visible && bar._label.visible && !bar._spinner.visible && !bar._microphone.visible && bar._settings.visible && bar._dismiss.visible && !bar._cancel.visible && !bar._stop.visible && !bar._copy.visible && !extension._bindings._active && global.display.focus_window?.get_title() === 'LemonVox Native Fixture' ? 'idle-error-recovery-visible' : 'idle-error-recovery-check-failed'; })" \
    idle-error-recovery-visible
assert_fixture_focus focused
capture_private_shell gnome-shell-error
error_dismiss="$(shell_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { Main.extensionManager.lookup('$uuid').stateObj._bar._dismiss.emit('clicked', null); return 'error-dismiss-clicked'; })")" || fail 'could not click private error dismiss control'
[[ "$error_dismiss" == *error-dismiss-clicked* ]] || {
    printf '%s\n' "$error_dismiss" >"$introspection_log"
    fail 'private error dismiss control did not emit clicked'
}
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => Main.extensionManager.lookup('$uuid').stateObj._bar.actor.visible ? 'error-still-visible' : 'error-dismissed')" \
    error-dismissed

phase='automatic-paste'
# Only the synthetic backend publishes text. The production extension performs
# the paste shortcut into the already-focused GTK field.
readonly synthetic_copy_text='Synthetic manual copy text'
kill -USR2 "$backend_pid"
wait_for_fixture_text "$synthetic_copy_text"
wait_for_backend_result ''
assert_fixture_focus focused
[[ ! -s "$fixture_activation" ]] || fail 'automatic paste unexpectedly activated the target field'
sleep 0.2
wait_for_fixture_text "$synthetic_copy_text"
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => Main.extensionManager.lookup('$uuid').stateObj._bar.actor.visible ? 'result-bar-still-visible' : 'result-bar-hidden')" \
    result-bar-hidden


phase='acknowledged-shortcuts'
set_shortcuts() {
    gdbus call --session --dest org.gnome.Shell \
        --object-path /com/itomek/LemonVox/Shortcuts \
        --method com.itomek.LemonVox.Shortcuts.SetShortcuts "$1" "$2"
}
accepted="$(set_shortcuts '<Control><Super>F9' '<Control><Super>F12')"
[[ "$accepted" == "(true, '')" ]] || fail 'available shortcut pair was not acknowledged'
# Mutter addKeybinding reports success for this reserved chord; actual grab
# availability must reject both roles and preserve the last usable pair.
gsettings set org.gnome.desktop.wm.keybindings cycle-panels "['<Control><Alt>Escape']"
for pair in toggle cancel; do
    if [[ "$pair" == toggle ]]; then
        rejected="$(set_shortcuts '<Control><Alt>Escape' '<Control><Super>F12')"
    else
        rejected="$(set_shortcuts '<Control><Super>F9' '<Control><Alt>Escape')"
    fi
    [[ "$rejected" == '(false,'* ]] || fail "reserved $pair shortcut was acknowledged"
done
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const b = Main.extensionManager.lookup('$uuid').stateObj._bindings; return b._toggleInstalled && !b._cancelInstalled && b._lastGood.toggle[0] === '<Control><Super>F9' && b._lastGood.cancel[0] === '<Control><Super>F12' ? 'ack-pair-preserved' : 'ack-pair-pending'; })" \
    ack-pair-preserved
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_F9'
wait_for_backend_state recording
wait_for_extension_state recording true
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_F12'
wait_for_backend_state idle
wait_for_extension_state idle false
printf 'PASS: native shortcut acknowledgement rejects compositor conflicts and preserves working delivery\n'

phase='rebind-shortcuts'
# Settings updates rebind both compositor shortcuts without accepting the old
# toggle. The private schema directory is the staged extension, never a host
# settings path.
readonly schema_dir="$test_root/data/gnome-shell/extensions/$uuid/schemas"
GSETTINGS_SCHEMA_DIR="$schema_dir" gsettings set org.gnome.shell.extensions.lemonvox toggle-shortcut "['<Control><Super>F10']"
GSETTINGS_SCHEMA_DIR="$schema_dir" gsettings set org.gnome.shell.extensions.lemonvox cancel-shortcut "['<Control><Super>F11']"
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const b = Main.extensionManager.lookup('$uuid').stateObj._bindings; return !b._rebindSource && b._toggleInstalled && b._lastGood.toggle[0] === '<Control><Super>F10' && b._lastGood.cancel[0] === '<Control><Super>F11' ? 'shortcuts-rebound' : 'shortcuts-pending'; })" \
    shortcuts-rebound
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Alt_L' 'Clutter.KEY_space'
sleep 0.2
assert_backend_state idle
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_F10'
wait_for_backend_state recording
wait_for_extension_state recording true
phase='rebound-cancel'
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_F11'
wait_for_backend_state idle
wait_for_extension_state idle false

phase='older-extension-acknowledgement'
# Simulate an enabled older extension that has working keybindings but lacks
# the new acknowledgement endpoint; do not substitute a successful settings write.
shell_eval "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const extension = Main.extensionManager.lookup('$uuid').stateObj; extension._shortcutObject.unexport(); extension._shortcutObject = null; return 'old-interface-simulated'; })" >"$test_root/older-extension-simulation.log"
if set_shortcuts '<Control><Super>F8' '<Control><Super>F9' >"$test_root/older-extension-ack.log" 2>&1; then
    fail 'enabled extension without acknowledgement interface accepted shortcuts'
fi
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => { const b = Main.extensionManager.lookup('$uuid').stateObj._bindings; return b._lastGood.toggle[0] === '<Control><Super>F10' && b._lastGood.cancel[0] === '<Control><Super>F11' ? 'older-pair-preserved' : 'older-pair-changed'; })" \
    older-pair-preserved
printf 'PASS: enabled older-extension interface simulation refuses acknowledgement and preserves bindings\n'

phase='disable-cancel'
# Put the service back into an active operation so disable must issue its
# best-effort Cancel before removing the only visible controls.
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_F10'
wait_for_backend_state recording
wait_for_extension_state recording true

disable_result="$(gdbus call --session \
    --dest org.gnome.Shell \
    --object-path /org/gnome/Shell \
    --method org.gnome.Shell.Extensions.DisableExtension "$uuid")" || fail 'GNOME Shell rejected extension disable'
[[ "$disable_result" == *true* ]] || {
    printf '%s\n' "$disable_result" >"$introspection_log"
    fail 'GNOME Shell reported extension disable failure'
}

inactive=0
for _attempt in $(seq 1 100); do
    info_inactive="$(gdbus call --session \
        --dest org.gnome.Shell \
        --object-path /org/gnome/Shell \
        --method org.gnome.Shell.Extensions.GetExtensionInfo "$uuid")" || true
    if [[ "$info_inactive" == *"'state': <2.0>"* || "$info_inactive" == *"'state': <6.0>"* ]]; then
        inactive=1
        break
    fi
    sleep 0.1
done
[[ "$inactive" == 1 ]] || {
    printf '%s\n' "$info_inactive" >"$introspection_log"
    fail 'extension did not return to inactive state'
}
wait_for_backend_state idle

# The inactive extension no longer owns the rebound toggle.
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_F10'
sleep 0.2
assert_backend_state idle


phase='ack-recovery'
if set_shortcuts '<Control><Super>F10' '<Control><Super>F11' >"$test_root/disabled-shortcut-ack.log" 2>&1; then
    fail 'disabled extension acknowledged shortcuts'
fi
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell \
    --method org.gnome.Shell.Extensions.EnableExtension "$uuid" >/dev/null
wait_for_eval \
    "import('resource:///org/gnome/shell/ui/main.js').then(Main => Main.extensionManager.lookup('$uuid').stateObj?._client.snapshot.available ? 'backend-ready' : 'backend-pending')" \
    backend-ready
accepted="$(set_shortcuts '<Control><Super>F10' '<Control><Super>F11')"
[[ "$accepted" == "(true, '')" ]] || fail 're-enabled extension did not recover shortcut acknowledgement'
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_F10'
wait_for_backend_state recording
wait_for_extension_state recording true
send_shortcut 'Clutter.KEY_Control_L, Clutter.KEY_Super_L' 'Clutter.KEY_F11'
wait_for_backend_state idle
wait_for_extension_state idle false
printf 'PASS: disabled extension refuses acknowledgement and re-enable restores shortcut delivery\n'

if rg -q '(JS ERROR|ERROR.*lemonvox@itomek\.com|SyntaxError)' "$shell_log"; then
    fail 'GNOME Shell logged an extension JavaScript error'
fi

printf 'PASS: Shell discovered, enabled, activated, disabled, and deactivated %s\n' "$uuid"
