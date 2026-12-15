import Clutter from 'gi://Clutter';
import GLib from 'gi://GLib';
import St from 'gi://St';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Spinner} from 'resource:///org/gnome/shell/ui/animation.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

import {activeState, barModel, normalizeBackendState, parsePalette, stateLabel} from './policy.js';

const CLIPBOARD = St.Clipboard.get_default();

function copyResult(snapshot, onCopied) {
    if (typeof snapshot.result !== 'string' || snapshot.result.length === 0)
        return;
    try {
        CLIPBOARD.set_text(St.ClipboardType.CLIPBOARD, snapshot.result);
    } catch (_error) {
        return;
    }
    // Never show dictated content in the Shell. The backend owns deletion after
    // the explicit clipboard transfer succeeds.
    onCopied();
}

function displayText(snapshot) {
    const state = normalizeBackendState(snapshot.state);
    return snapshot.message?.trim() || stateLabel(state);
}

function semanticButton(content, accessibleName, handler) {
    const button = new St.Button({
        ...(typeof content === 'string' ? {label: content} : {child: content}),
        can_focus: false,
        reactive: true,
        track_hover: true,
        style_class: 'button',
        accessible_name: accessibleName,
    });
    button.connect('clicked', handler);
    return button;
}

function applySemanticPalette(actor, label, buttons, serializedPalette) {
    const palette = parsePalette(serializedPalette);
    if (!palette) {
        actor.set_style(null);
        label.set_style(null);
        for (const button of buttons)
            button.set_style(null);
        return;
    }
    actor.set_style(`background-color: ${palette.windowBackground}; color: ${palette.windowForeground};`);
    label.set_style(`color: ${palette.windowForeground};`);
    for (const button of buttons) {
        button.set_style(`background-color: ${palette.cardBackground}; color: ${palette.cardForeground};`);
    }
}

export class SpeechBar {
    constructor(actions) {
        this._actions = actions;
        this._snapshot = {state: 'unavailable', message: '', result: '', palette: '', error: false};
        this.actor = new St.BoxLayout({
            reactive: false,
            can_focus: false,
            accessible_name: 'LemonVox dictation controls',
        });
        this._pulseSource = 0;
        // Keep the attached Cancel inside the input region, above the tile and Finish.
        this._panel = new St.Widget({layout_manager: new Clutter.FixedLayout()});
        this._tile = new St.Widget({style_class: 'popup-menu-content lemonvox-tile'});
        this._microphone = new St.Icon({icon_name: 'audio-input-microphone-symbolic', icon_size: 14});
        this._spinner = new Spinner(16, {hideOnStop: true});
        this._waveform = new St.BoxLayout({style_class: 'lemonvox-waveform'});
        // The Shell receives recording state, not audio samples. Use a static waveform glyph.
        this._barHeights = [8, 12, 14, 12, 8];
        for (const height of this._barHeights) {
            this._waveform.add_child(new St.Widget({
                style: `height: ${height}px;`,
                y_align: Clutter.ActorAlign.CENTER,
                style_class: 'lemonvox-wave',
            }));
        }
        this._divider = new St.Widget({style_class: 'lemonvox-divider'});
        this._stop = semanticButton(new St.Icon({icon_name: 'media-playback-stop-symbolic', icon_size: 12}),
            'Finish recording', () => this._actions.stop());
        this._stop.style_class = 'lemonvox-finish';
        this._cancel = semanticButton(new St.Icon({icon_name: 'window-close-symbolic', icon_size: 10}),
            'Cancel dictation', () => this._actions.cancel());
        this._cancel.add_style_class_name('lemonvox-cancel');
        for (const child of [this._tile, this._microphone, this._waveform, this._spinner,
            this._divider, this._stop, this._cancel])
            this._panel.add_child(child);
        this._theme = St.ThemeContext.get_for_stage(global.stage);
        this._scaleSignal = this._theme.connect('notify::scale-factor', () => this._layoutPanel());
        this._layoutPanel();

        this._recovery = new St.BoxLayout({style_class: 'popup-menu-content lemonvox-bar'});
        this._label = new St.Label({style_class: 'lemonvox-status', y_align: Clutter.ActorAlign.CENTER});
        this._dismiss = semanticButton(new St.Icon({icon_name: 'window-close-symbolic', icon_size: 16}),
            'Dismiss error', () => this._actions.cancel());
        this._copy = semanticButton('Copy', 'Copy result', () => copyResult(this._snapshot, this._actions.clearResult));
        this._settings = semanticButton('Settings', 'Open LemonVox settings', () => this._actions.settings());
        for (const child of [this._label, this._dismiss, this._copy, this._settings])
            this._recovery.add_child(child);
        this.actor.add_child(this._recovery);
        this.actor.add_child(this._panel);
        Main.layoutManager.addChrome(this.actor, {affectsInputRegion: true, trackFullscreen: true});
        this._monitorSignal = Main.layoutManager.connect('monitors-changed', () => this._position());
        this._positionSource = 0;
        this.actor.connect('notify::allocation', () => this._position());
        this.actor.hide();
    }

    _layoutPanel() {
        const k = this._theme.scale_factor;
        const place = (actor, x, y, width, height) => {
            actor.set_position(x * k, y * k);
            actor.set_size(width * k, height * k);
        };
        this._panel.set_size(128 * k, 40 * k);
        place(this._tile, 0, 8, 120, 32);
        place(this._microphone, 12, 16, 14, 16);
        place(this._waveform, 37, 15, 23, 18);
        place(this._spinner, 42, 16, 16, 16);
        place(this._divider, 81, 16, 1, 16);
        place(this._stop, 88, 10, 28, 28);
        place(this._cancel, 108, 0, 20, 20);
    }

    update(snapshot) {
        this._snapshot = snapshot;
        const state = normalizeBackendState(snapshot.state);
        const model = barModel(state, snapshot.result, snapshot.error);
        const active = activeState(state);
        this._panel.visible = active;
        this._microphone.visible = active;
        this._waveform.visible = this._divider.visible = model.showStop;
        this._microphone.accessible_name = stateLabel(state);
        if (active && !model.showStop) {
            this._spinner.accessible_name = stateLabel(state);
            if (!this._spinner.visible)
                this._spinner.play();
        } else {
            this._spinner.stop();
        }
        this._recovery.visible = this._label.visible = !active || snapshot.error;
        this._label.text = displayText(snapshot);
        this._stop.visible = model.showStop;
        this._cancel.visible = model.showCancel;
        this._dismiss.visible = model.showDismiss;
        this._copy.visible = model.showCopy;
        this._settings.visible = model.showSettings;
        applySemanticPalette(this._recovery, this._label,
            [this._dismiss, this._copy, this._settings], snapshot.palette);
        const palette = parsePalette(snapshot.palette);
        this._tile.set_style(palette ? `background-color: ${palette.windowBackground};` : null);
        for (const icon of [this._microphone, this._stop, this._spinner])
            icon.set_style(palette ? `color: ${palette.windowForeground};` : null);
        this._divider.set_style(palette ? `background-color: ${palette.windowForeground};` : null);
        this._cancel.set_style(palette
            ? `background-color: ${palette.windowBackground}; color: ${palette.windowForeground};`
            : null);
        this._setWarning(state === 'recording' && snapshot.recordingWarning === true);
        this.actor.visible = active || model.showCopy || model.showDismiss;
        if (this._positionSource) {
            GLib.source_remove(this._positionSource);
            this._positionSource = 0;
        }
        if (this.actor.visible) {
            this._positionSource = GLib.idle_add(GLib.PRIORITY_DEFAULT_IDLE, () => {
                this._positionSource = 0;
                this._position();
                return GLib.SOURCE_REMOVE;
            });
        }
    }

    _setWarning(enabled) {
        if (!enabled) {
            if (this._pulseSource)
                GLib.source_remove(this._pulseSource);
            this._pulseSource = 0;
            this._waveform.get_children().forEach((bar, i) => bar.set_style(`height: ${this._barHeights[i]}px;`));
            return;
        }
        if (this._pulseSource)
            return;
        const bars = this._waveform.get_children();
        const base = bars[0].get_theme_node().get_background_color();
        const started = GLib.get_monotonic_time();
        this._pulseSource = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 50, () => {
            const elapsed = (GLib.get_monotonic_time() - started) / 1000000;
            const mix = St.Settings.get().enable_animations ? (1 - Math.cos(Math.PI * elapsed)) / 2 : 1;
            const r = Math.round(base.red + (255 - base.red) * mix);
            const g = Math.round(base.green * (1 - mix));
            const b = Math.round(base.blue * (1 - mix));
            bars.forEach((bar, i) => bar.set_style(
                `height: ${this._barHeights[i]}px; background-color: rgb(${r}, ${g}, ${b});`));
            return GLib.SOURCE_CONTINUE;
        });
    }

    destroy() {
        this._setWarning(false);
        this._theme.disconnect(this._scaleSignal);
        if (this._monitorSignal)
            Main.layoutManager.disconnect(this._monitorSignal);
        this._monitorSignal = 0;
        if (this._positionSource)
            GLib.source_remove(this._positionSource);
        this._positionSource = 0;
        Main.layoutManager.removeChrome(this.actor);
        this.actor.destroy();
        this._actions = null;
    }

    _position() {
        const monitor = Main.layoutManager.primaryMonitor;
        if (!monitor || !this.actor.visible)
            return;
        const margin = 24;
        const x = Math.round(monitor.x + (monitor.width - this.actor.width) / 2);
        const y = Math.round(monitor.y + monitor.height - this.actor.height - margin);
        this.actor.set_position(x, y);
    }
}

export class LemonVoxIndicator {
    constructor(actions) {
        this._actions = actions;
        this._snapshot = {state: 'unavailable', message: '', result: '', error: false};
        this._indicator = new PanelMenu.Button(0.0, 'LemonVox', false);
        this._indicator.add_child(new St.Icon({
            icon_name: 'microphone-sensitivity-high-symbolic',
            style_class: 'system-status-icon',
        }));
        this._status = new PopupMenu.PopupMenuItem('LemonVox unavailable', {reactive: false});
        this._toggle = new PopupMenu.PopupMenuItem('Start dictation');
        this._stop = new PopupMenu.PopupMenuItem('Stop recording');
        this._cancel = new PopupMenu.PopupMenuItem('Cancel');
        this._copy = new PopupMenu.PopupMenuItem('Copy result');
        this._copyLast = new PopupMenu.PopupMenuItem('Copy Last Transcription');
        this._settings = new PopupMenu.PopupMenuItem('Settings');
        this._quit = new PopupMenu.PopupMenuItem('Quit');
        this._toggle.connect('activate', () => this._actions.toggle());
        this._stop.connect('activate', () => this._actions.stop());
        this._cancel.connect('activate', () => this._actions.cancel());
        this._copyLast.connect('activate', () => this._actions.copyLastTranscription());
        this._copy.connect('activate', () => copyResult(this._snapshot, this._actions.clearResult));
        this._settings.connect('activate', () => this._actions.settings());
        this._quit.connect('activate', () => this._actions.quit());
        this._indicator.menu.addMenuItem(this._status);
        this._indicator.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        this._indicator.menu.addMenuItem(this._toggle);
        this._indicator.menu.addMenuItem(this._stop);
        this._indicator.menu.addMenuItem(this._cancel);
        this._indicator.menu.addMenuItem(this._copy);
        this._indicator.menu.addMenuItem(this._copyLast);
        this._indicator.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        this._indicator.menu.addMenuItem(this._settings);
        this._indicator.menu.addMenuItem(this._quit);
        Main.panel.addToStatusArea('lemonvox', this._indicator);
    }

    update(snapshot) {
        this._snapshot = snapshot;
        const state = normalizeBackendState(snapshot.state);
        const model = barModel(state, snapshot.result, snapshot.error);
        this._status.label.text = displayText(snapshot);
        this._toggle.label.text = model.toggleLabel;
        this._stop.visible = model.showStop;
        this._cancel.visible = model.showCancel;
        this._copy.visible = model.showCopy;
        // Explicit requests are allowed to activate the D-Bus service. Other
        // controls require a live backend because their state is ambiguous.
        this._toggle.setSensitive(true);
        this._stop.setSensitive(snapshot.available && model.showStop);
        this._cancel.setSensitive(snapshot.available && model.showCancel);
        this._copy.setSensitive(model.showCopy);
        this._copyLast.setSensitive(snapshot.available && snapshot.hasLastTranscription === true && state !== 'inserting');
        this._settings.setSensitive(true);
        this._quit.setSensitive(snapshot.available);
    }

    destroy() {
        this._indicator.destroy();
        this._actions = null;
    }
}
