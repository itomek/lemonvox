#include "ui/settings_window.h"

#include "embedded_lemonade.h"
#include "common/utf.h"
#include "ui/settings_layout.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <oleacc.h>
#include <uxtheme.h>

#include <optional>
#include <utility>

namespace lemonvox::win {

namespace {

using settings::DeviceChoices;
using settings::ModelChoices;
using settings::ModelRole;
using settings::RecordStep;
using settings::StatusText;
using settings::TriggerChoices;

constexpr wchar_t kClassName[] = L"LemonVoxSettingsWindow";
constexpr wchar_t kTitle[] = L"LemonVox Settings";
constexpr const wchar_t *kCategories[] = {L"General", L"Models & Providers", L"Diagnostics", L"Advanced"};
constexpr int kControlCount = static_cast<int>(SettingsControl::count);
constexpr DWORD kWindowStyle = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX | WS_CLIPCHILDREN;
constexpr DWORD kWindowExStyle = WS_EX_CONTROLPARENT;
constexpr DWORD kImmersiveDarkMode = 20; // DWMWA_USE_IMMERSIVE_DARK_MODE
constexpr UINT_PTR kSubclassId = 0x4C56;
constexpr UINT kFocusRecorderMessage = WM_APP + 1;
// LiveSetting_Property_GUID {C12BCD8E-2A8E-4950-8AE7-3625111D58EB}; UIA LiveSetting Polite = 1.
constexpr GUID kLiveSettingProperty = {0xc12bcd8e, 0x2a8e, 0x4950, {0x8a, 0xe7, 0x36, 0x25, 0x11, 0x1d, 0x58, 0xeb}};
// PROPID_ACC_DESCRIPTION; oleacc.lib does not export the PROPID_ACC_* GUIDs.
constexpr GUID kDescriptionProperty = {0x4d48dfe4, 0xbd3f, 0x491f, {0xa6, 0x48, 0x49, 0x2d, 0x6f, 0x20, 0xc5, 0x88}};

enum class Kind { label, note, edit, multiline, recorder, combo, categories, button, default_button };

struct Spec {
    const wchar_t *text;
    Kind kind;
};

// Each label precedes its control so MSAA/UIA name the control after it and
// mnemonics (&) move focus to it.
constexpr Spec kSpecs[kControlCount] = {
    {L"Lemonade in &use", Kind::label},
    {L"", Kind::edit},
    {L"&Refresh models", Kind::button},
    {L"\u25CF Checking server\nChecking the saved server endpoint.", Kind::note},
    {L"", Kind::note},
    {L"&Transcription model", Kind::label},
    {L"", Kind::combo},
    {L"C&leanup model", Kind::label},
    {L"", Kind::combo},
    {L"Cleanup API and &thinking", Kind::label},
    {L"", Kind::combo},
    {L"Lemonade thinking off disables reasoning. Server default lets Lemonade decide. Compatible servers receive no Lemonade-specific thinking options.", Kind::note},
    {L"Set up transcription…", Kind::button},
    {L"Set up cleanup…", Kind::button},
    {L"Cancel setup", Kind::button},
    {L"Cleanup &prompt", Kind::label},
    {L"", Kind::multiline},
    {L"Reset to &default", Kind::button},
    {L"Dictation s&hortcut", Kind::label},
    {L"", Kind::combo},
    {L"&Custom shortcut", Kind::label},
    {L"", Kind::recorder},
    {L"Ca&ncellation shortcut", Kind::label},
    {L"", Kind::recorder},
    {L"Clear", Kind::button},
    {L"&Microphone", Kind::label},
    {L"", Kind::combo},
    {L"Microphone pri&vacy settings\u2026", Kind::button},
    {L"", Kind::categories},
    {L"", Kind::note},
    {L"", Kind::note},
    {L"", Kind::note},
    {L"Review recent dictation events without audio, transcripts or cleanup prompts.", Kind::note},
    {L"&Open diagnostics", Kind::button},
    {L"Appearance\nLemonVox follows your Windows light or dark theme.", Kind::note},
    {L"Use Built-in Lemonade", Kind::button},
};

bool system_prefers_dark() {
    DWORD value = 1;
    DWORD size = sizeof(value);
    if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
            L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size) != ERROR_SUCCESS) {
        return false;
    }
    return value == 0;
}

bool high_contrast_on() {
    HIGHCONTRASTW contrast{};
    contrast.cbSize = sizeof(contrast);
    return SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0)
        && (contrast.dwFlags & HCF_HIGHCONTRASTON) != 0;
}

std::uint32_t held_modifiers() {
    std::uint32_t modifiers = 0;
    if (GetKeyState(VK_CONTROL) < 0) modifiers |= MOD_CONTROL;
    if (GetKeyState(VK_MENU) < 0) modifiers |= MOD_ALT;
    if (GetKeyState(VK_SHIFT) < 0) modifiers |= MOD_SHIFT;
    if (GetKeyState(VK_LWIN) < 0 || GetKeyState(VK_RWIN) < 0) modifiers |= MOD_WIN;
    return modifiers;
}

bool is_plain_tab(const MSG &message) {
    return message.message == WM_KEYDOWN && message.wParam == VK_TAB
        && (held_modifiers() & (MOD_CONTROL | MOD_ALT | MOD_WIN)) == 0;
}

std::wstring window_text(HWND hwnd) {
    const int length = GetWindowTextLengthW(hwnd);
    std::wstring text(static_cast<size_t>(length) + 1, L'\0');
    const int copied = GetWindowTextW(hwnd, text.data(), length + 1);
    text.resize(static_cast<size_t>(copied > 0 ? copied : 0));
    return text;
}

void fill_combo(HWND combo, const std::vector<std::wstring> &labels, int selected) {
    SendMessageW(combo, WM_SETREDRAW, FALSE, 0);
    SendMessageW(combo, CB_RESETCONTENT, 0, 0);
    for (const auto &label : labels) SendMessageW(combo, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(label.c_str()));
    SendMessageW(combo, CB_SETCURSEL, static_cast<WPARAM>(selected), 0);
    SendMessageW(combo, WM_SETREDRAW, TRUE, 0);
    InvalidateRect(combo, nullptr, TRUE);
}

int combo_selection(HWND combo) {
    return static_cast<int>(SendMessageW(combo, CB_GETCURSEL, 0, 0));
}

} // namespace

int settings_control_id(SettingsControl control) {
    return 1000 + static_cast<int>(control);
}

class SettingsWindow::Impl : public std::enable_shared_from_this<SettingsWindow::Impl> {
public:
    Impl(HINSTANCE instance, SettingsServices services, std::string default_prompt)
        : instance_(instance), services_(std::move(services)), default_prompt_(std::move(default_prompt)) {}

    ~Impl() {
        destroy();
        if (font_) DeleteObject(font_);
        delete_brushes();
    }

    Impl(const Impl &) = delete;
    Impl &operator=(const Impl &) = delete;

    void show(const WinPreferences &current) {
        if (hwnd_) {
            if (IsIconic(hwnd_)) ShowWindow(hwnd_, SW_RESTORE);
            bring_forward();
            return;
        }
        if (!register_class()) return;
        original_.emplace(current);
        trigger_ = settings::trigger_round_trips(current.trigger) ? current.trigger : default_trigger();
        models_.clear();
        models_loaded_ = false;
        ++generation_;

        POINT cursor{};
        GetCursorPos(&cursor);
        MONITORINFO monitor{};
        monitor.cbSize = sizeof(monitor);
        GetMonitorInfoW(MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST), &monitor);
        // Creating on the target monitor gives the right DPI before the first layout.
        CreateWindowExW(kWindowExStyle, kClassName, kTitle, kWindowStyle, monitor.rcWork.left + 32,
            monitor.rcWork.top + 32, 320, 240, nullptr, nullptr, instance_, this);
        if (!hwnd_) return;
        dpi_ = static_cast<int>(GetDpiForWindow(hwnd_));
        page_ = settings::Page::general;
        create_controls();
        update_font();
        populate(current);
        set_shortcuts_editable(shortcuts_editable_);
        set_server_health(server_health_);
        apply_theme();
        apply_layout(true, nullptr);
        saved_focus_ = control(SettingsControl::categories);
        ShowWindow(hwnd_, SW_SHOWNORMAL);
        bring_forward();
        SetFocus(control(SettingsControl::categories));
        refresh();
    }

    void set_server_health(LVServerHealthStatus status) {
        server_health_ = status;
        if (!hwnd_) return;
        auto text = settings::server_health_text(status);
        if (original_) {
            const auto newline = text.find(L'\n');
            const std::wstring source = original_->endpoint == LV_BUILTIN_LEMONADE ? L"Built-in Lemonade"
                : L"Existing server · " + utf8_to_wide(original_->endpoint);
            text.replace(newline + 1, std::wstring::npos, source);
        }
        SetWindowTextW(control(SettingsControl::endpoint_hint), text.c_str());
        apply_layout(false, nullptr);
        InvalidateRect(control(SettingsControl::endpoint_hint), nullptr, TRUE);
        NotifyWinEvent(EVENT_OBJECT_NAMECHANGE, control(SettingsControl::endpoint_hint), OBJID_CLIENT, CHILDID_SELF);
    }

    void destroy() {
        if (installing_ && services_.cancel_install) services_.cancel_install();
        installing_ = false;
        ++setup_generation_;
        if (hwnd_) { save(); DestroyWindow(hwnd_); }
    }

    bool pre_translate(MSG *message) {
        if (!hwnd_ || !message) return false;
        if (message->hwnd != hwnd_ && !IsChild(hwnd_, message->hwnd)) return false;
        // While recording, keys go straight to the recorder untranslated so
        // Alt+letter cannot trigger a mnemonic and Enter/Esc stay recordable.
        if (recording_ && (message->hwnd == control(SettingsControl::recorder_edit)
                || message->hwnd == control(SettingsControl::cancellation_recorder_edit))
            && message->message >= WM_KEYFIRST && message->message <= WM_KEYLAST && !is_plain_tab(*message)) {
            DispatchMessageW(message);
            return true;
        }
        return IsDialogMessageW(hwnd_, message) != FALSE;
    }

    HWND hwnd() const { return hwnd_; }
    bool dark() const { return dark_; }

private:
    HWND control(SettingsControl which) const { return controls_[static_cast<int>(which)]; }

    bool register_class() {
        WNDCLASSEXW window_class{};
        window_class.cbSize = sizeof(window_class);
        window_class.lpfnWndProc = &Impl::window_proc;
        window_class.hInstance = instance_;
        window_class.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        window_class.lpszClassName = kClassName;
        return RegisterClassExW(&window_class) != 0 || GetLastError() == ERROR_CLASS_ALREADY_EXISTS;
    }

    void bring_forward() {
        SetForegroundWindow(hwnd_);
        BringWindowToTop(hwnd_);
    }

    void create_controls() {
        for (int index = 0; index < kControlCount; ++index) {
            const Spec &spec = kSpecs[index];
            const wchar_t *window_class = WC_STATICW;
            DWORD style = WS_CHILD | WS_VISIBLE;
            DWORD ex_style = 0;
            switch (spec.kind) {
            case Kind::label: style |= SS_LEFT; break;
            case Kind::note: style |= SS_LEFT | SS_NOPREFIX; break;
            case Kind::edit:
                window_class = WC_EDITW;
                style |= WS_TABSTOP | WS_GROUP | ES_AUTOHSCROLL;
                ex_style = WS_EX_CLIENTEDGE;
                break;
            case Kind::multiline:
                window_class = WC_EDITW;
                style |= WS_TABSTOP | WS_GROUP | WS_VSCROLL | ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN;
                ex_style = WS_EX_CLIENTEDGE;
                break;
            case Kind::recorder:
                window_class = WC_EDITW;
                style |= WS_TABSTOP | WS_GROUP | ES_AUTOHSCROLL; // keys are swallowed while focused
                ex_style = WS_EX_CLIENTEDGE;
                break;
            case Kind::combo:
                window_class = WC_COMBOBOXW;
                style |= WS_TABSTOP | WS_GROUP | WS_VSCROLL | CBS_DROPDOWNLIST;
                break;
            case Kind::categories:
                window_class = WC_LISTBOXW;
                style |= WS_TABSTOP | WS_GROUP | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT | LBS_OWNERDRAWFIXED | LBS_HASSTRINGS;
                break;
            case Kind::button:
                window_class = WC_BUTTONW;
                style |= WS_TABSTOP | WS_GROUP | BS_PUSHBUTTON;
                break;
            case Kind::default_button:
                window_class = WC_BUTTONW;
                style |= WS_TABSTOP | WS_GROUP | BS_DEFPUSHBUTTON;
                break;
            }
            const int id = settings_control_id(static_cast<SettingsControl>(index));
            controls_[index] = CreateWindowExW(ex_style, window_class, spec.text, style, 0, 0, 10, 10, hwnd_,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), instance_, nullptr);
        }
        // Keep stable control IDs while tabbing through the prompt before the setup actions.
        HWND previous = control(SettingsControl::reset_prompt_button);
        for (const auto id : {SettingsControl::install_asr_button, SettingsControl::install_cleanup_button,
                 SettingsControl::cancel_install_button}) {
            SetWindowPos(control(id), previous, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            previous = control(id);
        }
        const HWND categories = control(SettingsControl::categories);
        for (const auto *name : kCategories)
            SendMessageW(categories, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(name));
        SendMessageW(categories, LB_SETCURSEL, 0, 0);
        EnableWindow(control(SettingsControl::diagnostics_button), services_.open_diagnostics ? TRUE : FALSE);
        SetWindowSubclass(control(SettingsControl::recorder_edit), &Impl::recorder_proc, kSubclassId,
            reinterpret_cast<DWORD_PTR>(this));
        SetWindowSubclass(control(SettingsControl::cancellation_recorder_edit), &Impl::recorder_proc, kSubclassId,
            reinterpret_cast<DWORD_PTR>(this));
        SetWindowSubclass(control(SettingsControl::prompt_edit), &Impl::prompt_proc, kSubclassId,
            reinterpret_cast<DWORD_PTR>(this));
        SendMessageW(control(SettingsControl::endpoint_edit), EM_SETCUEBANNER, FALSE,
            reinterpret_cast<LPARAM>(L"http://127.0.0.1:13305/v1"));
        SendMessageW(control(SettingsControl::recorder_edit), EM_SETCUEBANNER, FALSE,
            reinterpret_cast<LPARAM>(L"Focus here, then press keys"));
        SendMessageW(control(SettingsControl::cancellation_recorder_edit), EM_SETCUEBANNER, FALSE,
            reinterpret_cast<LPARAM>(L"Hold Alt, Ctrl, or Shift, then press Esc"));
        for (const auto combo : {SettingsControl::asr_combo, SettingsControl::cleanup_combo}) {
            SendMessageW(control(combo), CB_SETCUEBANNER, 0, reinterpret_cast<LPARAM>(L"Choose a model"));
        }
        for (const auto combo : {SettingsControl::asr_combo, SettingsControl::cleanup_combo,
                 SettingsControl::shortcut_combo, SettingsControl::microphone_combo, SettingsControl::execution_combo}) {
            SendMessageW(control(combo), CB_SETMINVISIBLE, 10, 0);
        }
        for (const auto *mode : {L"Compatible server (server default)", L"Lemonade (thinking off)", L"Lemonade (server default)"}) {
            SendMessageW(control(SettingsControl::execution_combo), CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(mode));
        }
        annotate_accessibility();
    }

    // Live status announcements and descriptions for screen readers. Needs COM
    // on this thread; without it the window still works, only less chatty.
    void annotate_accessibility() {
        IAccPropServices *services = nullptr;
        if (FAILED(CoCreateInstance(__uuidof(CAccPropServices), nullptr, CLSCTX_INPROC_SERVER,
                __uuidof(IAccPropServices), reinterpret_cast<void **>(&services)))) {
            return;
        }
        VARIANT polite;
        VariantInit(&polite);
        polite.vt = VT_I4;
        polite.lVal = 1;
        services->SetHwndProp(control(SettingsControl::status), static_cast<DWORD>(OBJID_CLIENT), CHILDID_SELF,
            kLiveSettingProperty, polite);
        services->SetHwndPropStr(control(SettingsControl::categories), static_cast<DWORD>(OBJID_CLIENT),
            CHILDID_SELF, kDescriptionProperty, L"Settings categories. Use arrow keys to select a page.");
        services->SetHwndPropStr(control(SettingsControl::endpoint_edit), static_cast<DWORD>(OBJID_CLIENT),
            CHILDID_SELF, kDescriptionProperty, kSpecs[static_cast<int>(SettingsControl::endpoint_hint)].text);
        services->SetHwndPropStr(control(SettingsControl::cleanup_combo), static_cast<DWORD>(OBJID_CLIENT),
            CHILDID_SELF, kDescriptionProperty, kSpecs[static_cast<int>(SettingsControl::routing_note)].text);
        services->SetHwndPropStr(control(SettingsControl::recorder_edit), static_cast<DWORD>(OBJID_CLIENT),
            CHILDID_SELF, kDescriptionProperty,
            L"While focused, press the shortcut to record it. Esc cancels.");
        services->SetHwndPropStr(control(SettingsControl::cancellation_recorder_edit), static_cast<DWORD>(OBJID_CLIENT),
            CHILDID_SELF, kDescriptionProperty,
            L"While focused, hold Alt, Ctrl, or Shift and press Esc. Bare Esc cancels recording.");
        acc_services_ = services;
    }

    void clear_accessibility() {
        if (!acc_services_) return;
        MSAAPROPID live = kLiveSettingProperty;
        MSAAPROPID description = kDescriptionProperty;
        acc_services_->ClearHwndProps(control(SettingsControl::status), static_cast<DWORD>(OBJID_CLIENT),
            CHILDID_SELF, &live, 1);
        for (const auto which : {SettingsControl::categories, SettingsControl::endpoint_edit, SettingsControl::cleanup_combo,
                 SettingsControl::recorder_edit, SettingsControl::cancellation_recorder_edit}) {
            acc_services_->ClearHwndProps(control(which), static_cast<DWORD>(OBJID_CLIENT), CHILDID_SELF,
                &description, 1);
        }
        acc_services_->Release();
        acc_services_ = nullptr;
    }

    void populate(const WinPreferences &current) {
        populating_ = true;
        const std::wstring endpoint = utf8_to_wide(current.endpoint);
        SetWindowTextW(control(SettingsControl::endpoint_edit), endpoint.c_str());
        last_endpoint_ = settings::trim(endpoint);
        update_server_choice(current.endpoint);
        rebuild_models(current.asr_model, current.cleanup_model);
        SetWindowTextW(control(SettingsControl::prompt_edit),
            settings::to_edit_newlines(utf8_to_wide(current.cleanup_prompt)).c_str());
        const int execution = current.cleanup_backend == LV_CLEANUP_BACKEND_LEMONADE ?
            (current.cleanup_thinking == LV_CLEANUP_THINKING_SERVER_DEFAULT ? 2 : 1) : 0;
        SendMessageW(control(SettingsControl::execution_combo), CB_SETCURSEL, execution, 0);
        rebuild_trigger();
        cancellation_.reset();
        if (current.cancellation && settings::cancellation_round_trips(*current.cancellation)) {
            cancellation_ = current.cancellation;
        }
        update_cancellation_text();
        rebuild_devices(current.capture_device_id);
        populating_ = false;
    }

    std::string selected_model(ModelRole role) const {
        const ModelChoices &choices = role == ModelRole::transcription ? asr_choices_ : cleanup_choices_;
        const int index = combo_selection(
            control(role == ModelRole::transcription ? SettingsControl::asr_combo : SettingsControl::cleanup_combo));
        return index >= 0 && index < static_cast<int>(choices.ids.size()) ? choices.ids[index] : std::string();
    }

    void rebuild_models(const std::string &asr, const std::string &cleanup) {
        asr_choices_ = settings::build_model_choices(models_, ModelRole::transcription, asr, models_loaded_);
        cleanup_choices_ = settings::build_model_choices(models_, ModelRole::cleanup, cleanup, models_loaded_);
        fill_combo(control(SettingsControl::asr_combo), asr_choices_.labels, asr_choices_.selected);
        fill_combo(control(SettingsControl::cleanup_combo), cleanup_choices_.labels, cleanup_choices_.selected);
    }

    std::wstring selected_device() const {
        const int index = combo_selection(control(SettingsControl::microphone_combo));
        return index >= 0 && index < static_cast<int>(device_choices_.ids.size()) ? device_choices_.ids[index]
                                                                                   : std::wstring();
    }

    void rebuild_devices(const std::wstring &selected) {
        std::vector<SettingsDevice> devices;
        if (services_.list_devices) devices = services_.list_devices();
        device_choices_ = settings::build_device_choices(devices, selected);
        fill_combo(control(SettingsControl::microphone_combo), device_choices_.labels, device_choices_.selected);
    }

    void rebuild_trigger() {
        trigger_choices_ = settings::build_trigger_choices(trigger_);
        std::vector<std::wstring> labels;
        for (const auto &item : trigger_choices_.items) labels.push_back(item.label);
        fill_combo(control(SettingsControl::shortcut_combo), labels, trigger_choices_.selected);
        update_recorder_text();
    }

    void update_recorder_text() {
        const std::wstring text = trigger_.kind == TriggerKind::combination ? describe_trigger(trigger_) : L"";
        SetWindowTextW(control(SettingsControl::recorder_edit), text.c_str());
    }

    void update_cancellation_text() {
        const std::wstring text = cancellation_ ? describe_trigger(*cancellation_) : L"Not set";
        SetWindowTextW(control(SettingsControl::cancellation_recorder_edit), text.c_str());
    }

    void set_status(StatusText status) {
        status_ = std::move(status);
        const HWND label = control(SettingsControl::status);
        SetWindowTextW(label, status_.text.c_str());
        InvalidateRect(label, nullptr, TRUE);
        RECT rect{};
        GetWindowRect(label, &rect);
        if (measure(SettingsControl::status, rect.right - rect.left) > rect.bottom - rect.top) apply_layout(false, nullptr);
        NotifyWinEvent(EVENT_OBJECT_LIVEREGIONCHANGED, label, OBJID_CLIENT, CHILDID_SELF);
    }

    void update_server_choice(const std::string &endpoint) {
        const bool built_in = endpoint == LV_BUILTIN_LEMONADE;
        if (!built_in) external_endpoint_ = endpoint;
        SendMessageW(control(SettingsControl::endpoint_edit), EM_SETREADONLY, built_in, 0);
        SetWindowTextW(control(SettingsControl::switch_server_button),
            built_in ? L"Use Existing Server" : L"Use Built-in Lemonade");
    }

    void refresh() {
        const std::wstring endpoint = settings::trim(window_text(control(SettingsControl::endpoint_edit)));
        const std::wstring error = settings::validate_endpoint(endpoint);
        rebuild_devices(selected_device());
        if (!error.empty()) {
            ++generation_;
            set_status({error, true});
            return;
        }
        const std::uint64_t generation = ++generation_;
        last_endpoint_ = endpoint;
        installation_supported_ = false; models_loaded_ = false;
        set_status(settings::loading_status());
        if (!services_.refresh_models) return;
        std::weak_ptr<Impl> weak = weak_from_this();
        services_.refresh_models(wide_to_utf8(endpoint), [weak, generation](SettingsCatalogResult result) {
            if (const auto self = weak.lock()) self->on_models(generation, std::move(result));
        });
    }

    void on_models(std::uint64_t generation, SettingsCatalogResult result) {
        if (generation != generation_ || !hwnd_) return;
        installing_ = result.setup_active;
        for (const auto control_id : {SettingsControl::endpoint_edit, SettingsControl::refresh_button, SettingsControl::asr_combo, SettingsControl::cleanup_combo})
            EnableWindow(control(control_id), !installing_);
        if (result.status == SettingsCatalogResult::Status::ok) {
            const std::string asr = selected_model(ModelRole::transcription);
            const std::string cleanup = selected_model(ModelRole::cleanup);
            installation_supported_ = result.installation_supported;
            models_ = result.models;
            models_loaded_ = true;
            rebuild_models(asr, cleanup);
        }
        set_status(settings::catalog_status(result, last_endpoint_));
    }

    void install_model(ModelRole role) {
        if (installing_) return;
        if (settings::trim(window_text(control(SettingsControl::endpoint_edit))) != last_endpoint_) {
            set_status({L"Server endpoint changed. Refresh models before setup.", true}); return;
        }
        if (!installation_supported_ || !services_.install_model) {
            set_status({L"Automatic installation is unavailable for this server/version. Open its model manager, download a compatible transcription or chat model, then return and Refresh models. Settings are preserved.", true}); return;
        }
        std::string id = selected_model(role);
        ProtocolInventory catalog;
        for (const auto &m : models_) catalog.models.push_back({m.id, m.asr, m.cleanup, m.remote, m.installed, m.loaded, m.loaded_known, m.size_gb});
        const auto info = Protocol::model_setup(catalog, id, role == ModelRole::transcription ? LV_MODEL_ASR : LV_MODEL_CLEANUP, models_loaded_, installation_supported_);
        if (!info.can_install) { set_status({utf8_to_wide(info.message), false}); return; }
        const auto question = L"The inference server at " + last_endpoint_ + L" will download and store “" + utf8_to_wide(id)
            + L"”. Model files may be several GB and need network access, disk space and write permission on the server. Continue?";
        if (MessageBoxW(hwnd_, question.c_str(), L"Download model through the server?", MB_OKCANCEL | MB_ICONQUESTION | MB_DEFBUTTON2) != IDOK) return;
        const auto endpoint = wide_to_utf8(settings::trim(window_text(control(SettingsControl::endpoint_edit))));
        if (endpoint != wide_to_utf8(last_endpoint_) || selected_model(role) != id) {
            set_status({L"Selection or server changed. Refresh models and request setup again.", true}); return;
        }
        const auto generation = ++setup_generation_;
        installing_ = true;
        set_status({L"Installing through the inference server… Cancel setup asks its download worker to stop.", false});
        EnableWindow(control(SettingsControl::asr_combo), FALSE);
        EnableWindow(control(SettingsControl::cleanup_combo), FALSE);
        EnableWindow(control(SettingsControl::endpoint_edit), FALSE);
        EnableWindow(control(SettingsControl::refresh_button), FALSE);
        std::weak_ptr<Impl> weak = weak_from_this();
        services_.install_model(endpoint, id, role == ModelRole::transcription,
            [weak, generation, id, role](std::wstring message, bool finished, bool success) {
                const auto self = weak.lock();
                if (!self || !self->hwnd_ || self->setup_generation_ != generation) return;
                self->set_status({std::move(message), false});
                if (!finished) return;
                self->installing_ = false;
                EnableWindow(self->control(SettingsControl::asr_combo), TRUE);
                EnableWindow(self->control(SettingsControl::cleanup_combo), TRUE);
                EnableWindow(self->control(SettingsControl::endpoint_edit), TRUE);
                EnableWindow(self->control(SettingsControl::refresh_button), TRUE);
                if (success) {
                    const auto asr = role == ModelRole::transcription ? id : self->selected_model(ModelRole::transcription);
                    const auto cleanup = role == ModelRole::cleanup ? id : self->selected_model(ModelRole::cleanup);
                    self->rebuild_models(asr, cleanup);
                    self->refresh();
                }
            });
    }

    void set_suspended(bool suspended) {
        if (suspended_ == suspended) return;
        suspended_ = suspended;
        if (services_.set_trigger_suspended) services_.set_trigger_suspended(suspended);
    }

    enum class RecordingTarget { none, trigger, cancellation };

    HWND recorder_control(RecordingTarget target) const {
        return control(target == RecordingTarget::cancellation
            ? SettingsControl::cancellation_recorder_edit : SettingsControl::recorder_edit);
    }

    void begin_recording(RecordingTarget target) {
        if (recording_ || !shortcuts_editable_) return;
        recording_ = true;
        recording_target_ = target;
        set_suspended(true);
        SetWindowTextW(recorder_control(target), settings::kRecorderPrompt);
    }

    void end_recording() {
        if (!recording_) return;
        recording_ = false;
        recording_target_ = RecordingTarget::none;
        set_suspended(false);
        update_recorder_text();
        update_cancellation_text();
    }

public:
    void set_shortcuts_editable(bool editable) {
        if (shortcuts_editable_ == editable && !hwnd_) return;
        const bool recorder_focused = hwnd_ && (GetFocus() == control(SettingsControl::recorder_edit)
            || GetFocus() == control(SettingsControl::cancellation_recorder_edit));
        shortcuts_editable_ = editable;
        if (!editable) end_recording();
        if (!hwnd_) return;
        for (const auto control_id : {SettingsControl::shortcut_combo, SettingsControl::recorder_edit,
                 SettingsControl::cancellation_recorder_edit, SettingsControl::cancellation_clear_button}) {
            EnableWindow(control(control_id), editable ? TRUE : FALSE);
        }
        if (!editable && recorder_focused) SetFocus(control(SettingsControl::categories));
    }

private:
    void on_recorder_key(RecordingTarget target, std::uint32_t virtual_key) {
        const RecordStep step = target == RecordingTarget::cancellation
            ? settings::record_cancellation_key(virtual_key, held_modifiers())
            : settings::record_key(virtual_key, held_modifiers());
        const HWND recorder = recorder_control(target);
        switch (step.outcome) {
        case RecordStep::Outcome::pending:
            SetWindowTextW(recorder, step.display.c_str());
            break;
        case RecordStep::Outcome::rejected:
            SetWindowTextW(recorder, settings::kRecorderPrompt);
            set_status({step.display, true});
            break;
        case RecordStep::Outcome::canceled:
            SetFocus(target == RecordingTarget::cancellation
                ? control(SettingsControl::cancellation_clear_button) : control(SettingsControl::shortcut_combo));
            break;
        case RecordStep::Outcome::captured:
            if (target == RecordingTarget::cancellation) cancellation_ = step.binding;
            else trigger_ = step.binding;
            recording_ = false;
            recording_target_ = RecordingTarget::none;
            set_suspended(false);
            rebuild_trigger();
            update_cancellation_text();
            SetFocus(target == RecordingTarget::cancellation
                ? control(SettingsControl::cancellation_clear_button) : control(SettingsControl::shortcut_combo));
            save();
            break;
        }
    }

    void on_shortcut_command(WORD code) {
        const HWND combo = control(SettingsControl::shortcut_combo);
        const int index = combo_selection(combo);
        if (index < 0 || index >= static_cast<int>(trigger_choices_.items.size())) return;
        const auto &item = trigger_choices_.items[index];
        if (code == CBN_SELCHANGE && !item.custom) {
            trigger_ = item.binding;
            update_recorder_text();
        } else if (code == CBN_CLOSEUP && item.custom) {
            SendMessageW(combo, CB_SETCURSEL, static_cast<WPARAM>(trigger_choices_.selected), 0);
            PostMessageW(hwnd_, kFocusRecorderMessage, 0, 0);
        } else if (code == CBN_KILLFOCUS && item.custom) {
            rebuild_trigger();
        }
        if (!item.custom) trigger_choices_.selected = index;
    }

    void save() {
        if (!hwnd_ || populating_ || !original_) return;
        KillTimer(hwnd_, 2);
        WinPreferences preferences = *original_;
        const auto endpoint = settings::trim(window_text(control(SettingsControl::endpoint_edit)));
        const auto endpoint_error = settings::validate_endpoint(endpoint);
        SetWindowTextW(control(SettingsControl::endpoint_error), endpoint_error.c_str());
        if (endpoint_error.empty()) preferences.endpoint = wide_to_utf8(endpoint);
        const auto prompt = settings::from_edit_newlines(window_text(control(SettingsControl::prompt_edit)));
        const auto prompt_error = settings::validate_prompt(prompt);
        SetWindowTextW(control(SettingsControl::prompt_error), prompt_error.c_str());
        if (prompt_error.empty()) preferences.cleanup_prompt = wide_to_utf8(prompt);
        preferences.asr_model = selected_model(ModelRole::transcription);
        preferences.cleanup_model = selected_model(ModelRole::cleanup);
        const int execution = combo_selection(control(SettingsControl::execution_combo));
        preferences.cleanup_backend = execution == 1 || execution == 2 ? LV_CLEANUP_BACKEND_LEMONADE : LV_CLEANUP_BACKEND_GENERIC;
        // Generic mode does not erase a separately saved Lemonade thinking preference.
        if (execution != 0) preferences.cleanup_thinking = execution == 2 ? LV_CLEANUP_THINKING_SERVER_DEFAULT : LV_CLEANUP_THINKING_DISABLED;
        preferences.capture_device_id = selected_device();
        preferences.trigger = trigger_;
        preferences.cancellation = cancellation_;
        bool shortcuts_changed = preferences.trigger != original_->trigger || preferences.cancellation != original_->cancellation;
        std::wstring trigger_error;
        if (shortcuts_changed) {
            if (!shortcuts_editable_) {
                trigger_error = L"Finish or cancel the current dictation before changing shortcuts.";
            } else if (preferences.cancellation && preferences.trigger == *preferences.cancellation) {
                trigger_error = L"Use a different shortcut to cancel dictation.";
            } else if (services_.apply_shortcuts && !services_.apply_shortcuts(preferences.trigger, preferences.cancellation, &trigger_error)
                && trigger_error.empty()) {
                trigger_error = L"Shortcut unavailable. Choose another shortcut.";
            }
            if (!trigger_error.empty()) {
                preferences.trigger = original_->trigger;
                preferences.cancellation = original_->cancellation;
                shortcuts_changed = false;
            }
        }
        SetWindowTextW(control(SettingsControl::shortcut_error), trigger_error.c_str());
        apply_layout(false, nullptr);
        const auto &old = *original_;
        const bool changed = preferences.endpoint != old.endpoint || preferences.asr_model != old.asr_model
            || preferences.cleanup_model != old.cleanup_model || preferences.cleanup_prompt != old.cleanup_prompt
            || preferences.cleanup_backend != old.cleanup_backend || preferences.cleanup_thinking != old.cleanup_thinking
            || shortcuts_changed || preferences.capture_device_id != old.capture_device_id;
        if (!changed) return;
        if (services_.save && !services_.save(preferences)) {
            std::wstring rollback_error;
            if (shortcuts_changed && services_.apply_shortcuts && !services_.apply_shortcuts(old.trigger, old.cancellation, &rollback_error)) {
                SetWindowTextW(control(SettingsControl::shortcut_error), L"Could not restore the shortcut. Re-select the saved shortcut or restart LemonVox.");
            }
            set_status({L"Changes could not be saved. Check access to Windows user settings and try again. Previous settings are retained.", true});
            return;
        }
        const bool server_changed = preferences.endpoint != old.endpoint;
        original_ = preferences;
        if (server_changed) {
            update_server_choice(preferences.endpoint);
            set_server_health(server_health_);
        }
    }

    void update_font() {
        NONCLIENTMETRICSW metrics{};
        metrics.cbSize = sizeof(metrics);
        SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0, static_cast<UINT>(dpi_));
        const HFONT font = CreateFontIndirectW(&metrics.lfMessageFont);
        for (const HWND child : controls_) SendMessageW(child, WM_SETFONT, reinterpret_cast<WPARAM>(font), FALSE);
        if (font_) DeleteObject(font_);
        font_ = font;
        const HDC dc = GetDC(hwnd_);
        const HGDIOBJ old = SelectObject(dc, font_);
        TEXTMETRICW text_metrics{};
        GetTextMetricsW(dc, &text_metrics);
        SelectObject(dc, old);
        ReleaseDC(hwnd_, dc);
        line_height_ = text_metrics.tmHeight > 0 ? text_metrics.tmHeight : MulDiv(16, dpi_, 96);
        SendMessageW(control(SettingsControl::categories), LB_SETITEMHEIGHT, 0, line_height_ + MulDiv(16, dpi_, 96));
    }

    int measure(SettingsControl which, int width) const {
        const std::wstring text = window_text(control(which));
        if (text.empty()) return 0;
        const HDC dc = GetDC(hwnd_);
        const HGDIOBJ old = SelectObject(dc, font_);
        RECT rect{0, 0, width > 0 ? width : 10000, 0};
        const UINT format = DT_CALCRECT | (width > 0 ? DT_WORDBREAK | DT_NOPREFIX : DT_SINGLELINE);
        DrawTextW(dc, text.c_str(), -1, &rect, format);
        SelectObject(dc, old);
        ReleaseDC(hwnd_, dc);
        return width > 0 ? rect.bottom - rect.top : rect.right - rect.left;
    }

    void apply_layout(bool center, const RECT *suggested) {
        const settings::Layout layout = settings::compute_layout(dpi_, line_height_,
            [this](SettingsControl which, int width) { return measure(which, width); }, page_,
            services_.built_in_available || (original_ && original_->endpoint == LV_BUILTIN_LEMONADE));
        const HDWP batch = BeginDeferWindowPos(kControlCount);
        HDWP positions = batch;
        for (int index = 0; index < kControlCount; ++index) {
            const RECT &rect = layout.rects[index];
            ShowWindow(controls_[index], rect.right > rect.left && rect.bottom > rect.top ? SW_SHOWNA : SW_HIDE);
            int height = rect.bottom - rect.top;
            if (kSpecs[index].kind == Kind::combo) height += MulDiv(240, dpi_, 96);
            if (positions) {
                positions = DeferWindowPos(positions, controls_[index], nullptr, rect.left, rect.top,
                    rect.right - rect.left, height, SWP_NOZORDER | SWP_NOACTIVATE);
            }
        }
        if (positions) EndDeferWindowPos(positions);

        RECT frame{0, 0, layout.client.cx, layout.client.cy};
        AdjustWindowRectExForDpi(&frame, kWindowStyle, FALSE, kWindowExStyle, static_cast<UINT>(dpi_));
        const int width = frame.right - frame.left;
        const int height = frame.bottom - frame.top;
        if (suggested) {
            SetWindowPos(hwnd_, nullptr, suggested->left, suggested->top, width, height, SWP_NOZORDER | SWP_NOACTIVATE);
        } else if (center) {
            MONITORINFO monitor{};
            monitor.cbSize = sizeof(monitor);
            GetMonitorInfoW(MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST), &monitor);
            const RECT &work = monitor.rcWork;
            const int x = work.left + std::max(0L, (work.right - work.left - width) / 2);
            const int y = work.top + std::max(0L, (work.bottom - work.top - height) / 2);
            SetWindowPos(hwnd_, nullptr, x, y, width, height, SWP_NOZORDER | SWP_NOACTIVATE);
        } else {
            SetWindowPos(hwnd_, nullptr, 0, 0, width, height, SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOMOVE);
        }
    }

    void delete_brushes() {
        if (background_brush_) DeleteObject(background_brush_);
        if (field_brush_) DeleteObject(field_brush_);
        background_brush_ = field_brush_ = nullptr;
    }

    void apply_theme() {
        const bool contrast = high_contrast_on();
        dark_ = !contrast && system_prefers_dark();
        const BOOL dark_frame = dark_ ? TRUE : FALSE;
        DwmSetWindowAttribute(hwnd_, kImmersiveDarkMode, &dark_frame, sizeof(dark_frame));
        if (dark_) {
            background_ = RGB(32, 32, 32);
            field_ = RGB(45, 45, 45);
            text_ = RGB(255, 255, 255);
            secondary_ = RGB(204, 204, 204);
            error_ = RGB(255, 153, 164);
        } else {
            background_ = GetSysColor(COLOR_WINDOW);
            field_ = GetSysColor(COLOR_WINDOW);
            text_ = GetSysColor(COLOR_WINDOWTEXT);
            secondary_ = contrast ? text_ : RGB(92, 92, 92);
            error_ = contrast ? text_ : RGB(196, 43, 28);
        }
        delete_brushes();
        background_brush_ = CreateSolidBrush(background_);
        field_brush_ = CreateSolidBrush(field_);
        for (int index = 0; index < kControlCount; ++index) {
            const wchar_t *theme = nullptr;
            if (dark_) {
                switch (kSpecs[index].kind) {
                case Kind::edit: case Kind::recorder: case Kind::combo: theme = L"DarkMode_CFD"; break;
                case Kind::multiline: case Kind::button: case Kind::default_button: theme = L"DarkMode_Explorer"; break;
                case Kind::categories: case Kind::label: case Kind::note: break;
                }
            }
            if (kSpecs[index].kind == Kind::label || kSpecs[index].kind == Kind::note) continue;
            SetWindowTheme(controls_[index], theme, nullptr);
            if (kSpecs[index].kind == Kind::combo) {
                COMBOBOXINFO info{};
                info.cbSize = sizeof(info);
                if (GetComboBoxInfo(controls_[index], &info) && info.hwndList) {
                    SetWindowTheme(info.hwndList, dark_ ? L"DarkMode_Explorer" : nullptr, nullptr);
                }
            }
        }
        RedrawWindow(hwnd_, nullptr, nullptr, RDW_INVALIDATE | RDW_ERASE | RDW_FRAME | RDW_ALLCHILDREN);
    }

    LRESULT color_control(UINT message, HDC dc, HWND child) {
        const bool field = message != WM_CTLCOLORSTATIC && message != WM_CTLCOLORBTN;
        COLORREF color = text_;
        if ((child == control(SettingsControl::status) && status_.error)
            || child == control(SettingsControl::endpoint_error) || child == control(SettingsControl::prompt_error)
            || child == control(SettingsControl::shortcut_error)) color = error_;
        if (child == control(SettingsControl::endpoint_hint) || child == control(SettingsControl::routing_note)) {
            color = secondary_;
        }
        if (child == control(SettingsControl::endpoint_hint) && !high_contrast_on()) {
            if (server_health_ == LV_SERVER_HEALTH_CONNECTED) color = dark_ ? RGB(90, 210, 125) : RGB(20, 115, 50);
            else if (server_health_ == LV_SERVER_HEALTH_DISCONNECTED) color = error_;
        }
        SetTextColor(dc, color);
        SetBkColor(dc, field ? field_ : background_);
        return reinterpret_cast<LRESULT>(field ? field_brush_ : background_brush_);
    }

    void on_command(int id, WORD code) {
        if (id == IDOK) { save(); return; }
        if (id == IDCANCEL) { destroy(); return; }
        if (id == settings_control_id(SettingsControl::categories)) {
            if (code == LBN_SELCHANGE) {
                const auto index = SendMessageW(control(SettingsControl::categories), LB_GETCURSEL, 0, 0);
                if (index != LB_ERR) {
                    page_ = static_cast<settings::Page>(index);
                    apply_layout(false, nullptr);
                }
            }
            return;
        }
        if (!populating_ && (code == CBN_SELCHANGE || code == EN_KILLFOCUS)) {
            // Shortcut selection is committed after on_shortcut_command updates trigger_.
            if (id != settings_control_id(SettingsControl::shortcut_combo)) save();
        }
        if (!populating_ && code == EN_CHANGE && (id == settings_control_id(SettingsControl::endpoint_edit)
                || id == settings_control_id(SettingsControl::prompt_edit))) SetTimer(hwnd_, 2, 350, nullptr);
        switch (static_cast<SettingsControl>(id - 1000)) {
        case SettingsControl::diagnostics_button:
            if (code == BN_CLICKED && services_.open_diagnostics) services_.open_diagnostics();
            break;
        case SettingsControl::install_asr_button:
            if (code == BN_CLICKED) install_model(ModelRole::transcription);
            break;
        case SettingsControl::install_cleanup_button:
            if (code == BN_CLICKED) install_model(ModelRole::cleanup);
            break;
        case SettingsControl::cancel_install_button:
            if (code == BN_CLICKED && installing_) {
                if (services_.cancel_install) services_.cancel_install();
                set_status({L"Canceling on the server; waiting for the download worker to stop…", false});
            }
            break;
        case SettingsControl::refresh_button:
            if (code == BN_CLICKED) refresh();
            break;
        case SettingsControl::switch_server_button:
            if (code == BN_CLICKED && !installing_ && original_) {
                const auto previous = original_->endpoint;
                const auto next = previous == LV_BUILTIN_LEMONADE ? external_endpoint_ : LV_BUILTIN_LEMONADE;
                SetWindowTextW(control(SettingsControl::endpoint_edit), utf8_to_wide(next).c_str());
                save();
                if (original_->endpoint == next) refresh();
                else SetWindowTextW(control(SettingsControl::endpoint_edit), utf8_to_wide(previous).c_str());
            }
            break;
        case SettingsControl::reset_prompt_button:
            if (code == BN_CLICKED) {
                SetWindowTextW(control(SettingsControl::prompt_edit),
                    settings::to_edit_newlines(utf8_to_wide(default_prompt_)).c_str());
                // Multiline edits do not send EN_CHANGE for WM_SETTEXT.
                save();
            }
            break;
        case SettingsControl::privacy_button:
            if (code == BN_CLICKED && services_.open_microphone_privacy) services_.open_microphone_privacy();
            break;
        case SettingsControl::endpoint_edit:
            if (code == EN_CHANGE && !populating_
                && settings::trim(window_text(control(SettingsControl::endpoint_edit))) != last_endpoint_) {
                ++generation_;
                set_status(settings::endpoint_changed_status());
            }
            break;
        case SettingsControl::asr_combo:
        case SettingsControl::cleanup_combo:
            if (code == CBN_SELCHANGE && !installing_) {
                const auto role = static_cast<SettingsControl>(id - 1000) == SettingsControl::asr_combo ? ModelRole::transcription : ModelRole::cleanup;
                ProtocolInventory catalog;
                for (const auto &m : models_) catalog.models.push_back({m.id, m.asr, m.cleanup, m.remote, m.installed, m.loaded, m.loaded_known, m.size_gb});
                set_status({utf8_to_wide(Protocol::model_setup(catalog, selected_model(role), role == ModelRole::transcription ? LV_MODEL_ASR : LV_MODEL_CLEANUP, models_loaded_, installation_supported_).message), false});
            }
            break;
        case SettingsControl::shortcut_combo:
            on_shortcut_command(code);
            if (code == CBN_SELCHANGE && !recording_) save();
            break;
        case SettingsControl::cancellation_clear_button:
            if (code == BN_CLICKED && shortcuts_editable_) {
                cancellation_.reset();
                update_cancellation_text();
                save();
            }
            break;
        default:
            break;
        }
    }

    LRESULT handle(UINT message, WPARAM wparam, LPARAM lparam) {
        switch (message) {
        case WM_DRAWITEM: {
            const auto &item = *reinterpret_cast<const DRAWITEMSTRUCT *>(lparam);
            if (item.hwndItem != control(SettingsControl::categories) || item.itemID >= std::size(kCategories)) break;
            const bool selected = (item.itemState & ODS_SELECTED) != 0;
            FillRect(item.hDC, &item.rcItem, selected ? GetSysColorBrush(COLOR_HIGHLIGHT) : field_brush_);
            SetTextColor(item.hDC, selected ? GetSysColor(COLOR_HIGHLIGHTTEXT) : text_);
            SetBkMode(item.hDC, TRANSPARENT);
            RECT rect = item.rcItem;
            rect.left += MulDiv(14, dpi_, 96);
            DrawTextW(item.hDC, kCategories[item.itemID], -1, &rect, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
            if (item.itemState & ODS_FOCUS) DrawFocusRect(item.hDC, &item.rcItem);
            return TRUE;
        }
        case WM_COMMAND:
            on_command(LOWORD(wparam), HIWORD(wparam));
            return 0;
        case DM_GETDEFID:
            return 0;
        case WM_TIMER:
            if (wparam == 2) save();
            return 0;
        case WM_CLOSE:
            destroy();
            return 0;
        case WM_CTLCOLORSTATIC: case WM_CTLCOLOREDIT: case WM_CTLCOLORLISTBOX: case WM_CTLCOLORBTN:
            if (background_brush_) {
                return color_control(message, reinterpret_cast<HDC>(wparam), reinterpret_cast<HWND>(lparam));
            }
            break;
        case WM_ERASEBKGND: {
            RECT client{};
            GetClientRect(hwnd_, &client);
            FillRect(reinterpret_cast<HDC>(wparam), &client,
                background_brush_ ? background_brush_ : GetSysColorBrush(COLOR_WINDOW));
            return 1;
        }
        case WM_ACTIVATE:
            if (LOWORD(wparam) == WA_INACTIVE) {
                const HWND focus = GetFocus();
                if (focus && IsChild(hwnd_, focus)) saved_focus_ = focus;
            } else {
                // Returning to the recorder would silently re-arm recording.
                if (saved_focus_ == control(SettingsControl::recorder_edit)) {
                    saved_focus_ = control(SettingsControl::shortcut_combo);
                } else if (saved_focus_ == control(SettingsControl::cancellation_recorder_edit)) {
                    saved_focus_ = control(SettingsControl::cancellation_clear_button);
                }
                if (saved_focus_ && IsWindow(saved_focus_)) SetFocus(saved_focus_);
            }
            return 0;
        case kFocusRecorderMessage:
            if (shortcuts_editable_) SetFocus(control(SettingsControl::recorder_edit));
            return 0;
        case WM_DPICHANGED:
            dpi_ = HIWORD(wparam);
            update_font();
            apply_layout(false, reinterpret_cast<const RECT *>(lparam));
            return 0;
        case WM_SETTINGCHANGE:
            if (wparam == SPI_SETNONCLIENTMETRICS) {
                update_font();
                apply_layout(false, nullptr);
            }
            if (lparam && lstrcmpiW(reinterpret_cast<const wchar_t *>(lparam), L"ImmersiveColorSet") == 0) {
                apply_theme();
            }
            break;
        case WM_SYSCOLORCHANGE:
        case WM_THEMECHANGED:
            apply_theme();
            break;
        case WM_DESTROY:
            recording_ = false;
            recording_target_ = RecordingTarget::none;
            set_suspended(false);
            clear_accessibility();
            break;
        case WM_NCDESTROY:
            ++generation_;
            hwnd_ = nullptr;
            for (auto &child : controls_) child = nullptr;
            saved_focus_ = nullptr;
            break;
        default:
            break;
        }
        return DefWindowProcW(hwnd_, message, wparam, lparam);
    }

    static LRESULT CALLBACK window_proc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
        if (message == WM_NCCREATE) {
            auto *self = static_cast<Impl *>(reinterpret_cast<CREATESTRUCTW *>(lparam)->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
            self->hwnd_ = hwnd;
        }
        auto *self = reinterpret_cast<Impl *>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        if (!self || self->hwnd_ != hwnd) return DefWindowProcW(hwnd, message, wparam, lparam);
        return self->handle(message, wparam, lparam);
    }

    static LRESULT CALLBACK recorder_proc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam, UINT_PTR,
        DWORD_PTR data) {
        auto *self = reinterpret_cast<Impl *>(data);
        const RecordingTarget target = hwnd == self->control(SettingsControl::cancellation_recorder_edit)
            ? RecordingTarget::cancellation : RecordingTarget::trigger;
        switch (message) {
        case WM_GETDLGCODE: {
            const auto *pending = reinterpret_cast<const MSG *>(lparam);
            const LRESULT code = DefSubclassProc(hwnd, message, wparam, lparam);
            if (pending && is_plain_tab(*pending)) return code & ~(DLGC_WANTALLKEYS | DLGC_WANTTAB | DLGC_WANTMESSAGE);
            return code | DLGC_WANTALLKEYS | DLGC_WANTCHARS | (pending ? DLGC_WANTMESSAGE : 0);
        }
        case WM_SETFOCUS: {
            const LRESULT result = DefSubclassProc(hwnd, message, wparam, lparam);
            self->begin_recording(target);
            HideCaret(hwnd);
            return result;
        }
        case WM_KILLFOCUS:
            self->end_recording();
            self->save();
            break;
        case WM_KEYDOWN: case WM_SYSKEYDOWN:
            if (self->recording_ && self->recording_target_ == target) {
                self->on_recorder_key(target, static_cast<std::uint32_t>(wparam));
                return 0;
            }
            break;
        case WM_KEYUP: case WM_SYSKEYUP: case WM_CHAR: case WM_SYSCHAR: case WM_DEADCHAR: case WM_SYSDEADCHAR:
        case WM_IME_STARTCOMPOSITION: case WM_IME_COMPOSITION: case WM_IME_ENDCOMPOSITION: case WM_IME_CHAR:
            if (self->recording_ && self->recording_target_ == target) return 0;
            break;
        case WM_CONTEXTMENU: case WM_PASTE: case WM_CUT: case WM_CLEAR:
            return 0;
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, &Impl::recorder_proc, kSubclassId);
            break;
        default:
            break;
        }
        return DefSubclassProc(hwnd, message, wparam, lparam);
    }

    // A multiline edit wants every key; give Tab and Esc back to the dialog so
    // keyboard users are never trapped and Esc still closes Settings.
    static LRESULT CALLBACK prompt_proc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam, UINT_PTR, DWORD_PTR) {
        if (message == WM_GETDLGCODE) {
            LRESULT code = DefSubclassProc(hwnd, message, wparam, lparam);
            const auto *pending = reinterpret_cast<const MSG *>(lparam);
            if (pending && pending->message == WM_KEYDOWN && (pending->wParam == VK_TAB || pending->wParam == VK_ESCAPE)) {
                code &= ~(DLGC_WANTALLKEYS | DLGC_WANTTAB | DLGC_WANTMESSAGE);
            }
            return code;
        }
        if (message == WM_NCDESTROY) RemoveWindowSubclass(hwnd, &Impl::prompt_proc, kSubclassId);
        return DefSubclassProc(hwnd, message, wparam, lparam);
    }

    HINSTANCE instance_;
    SettingsServices services_;
    LVServerHealthStatus server_health_ = LV_SERVER_HEALTH_CHECKING;
    std::string default_prompt_;
    HWND hwnd_ = nullptr;
    HWND controls_[kControlCount] = {};
    HWND saved_focus_ = nullptr;
    HFONT font_ = nullptr;
    int dpi_ = 96;
    int line_height_ = 16;
    IAccPropServices *acc_services_ = nullptr;

    std::optional<WinPreferences> original_;
    std::vector<SettingsModelOption> models_;
    bool models_loaded_ = false;
    bool installation_supported_ = false, installing_ = false;
    std::uint64_t setup_generation_ = 0;
    ModelChoices asr_choices_;
    ModelChoices cleanup_choices_;
    DeviceChoices device_choices_;
    TriggerChoices trigger_choices_;
    TriggerBinding trigger_;
    std::optional<TriggerBinding> cancellation_;
    bool recording_ = false;
    RecordingTarget recording_target_ = RecordingTarget::none;
    bool suspended_ = false;
    bool shortcuts_editable_ = true;
    bool populating_ = false;
    settings::Page page_ = settings::Page::general;
    std::uint64_t generation_ = 0;
    std::wstring last_endpoint_;
    std::string external_endpoint_ = LV_DEFAULT_LEMONADE;
    StatusText status_;

    bool dark_ = false;
    COLORREF background_ = 0;
    COLORREF field_ = 0;
    COLORREF text_ = 0;
    COLORREF secondary_ = 0;
    COLORREF error_ = 0;
    HBRUSH background_brush_ = nullptr;
    HBRUSH field_brush_ = nullptr;
};

SettingsWindow::SettingsWindow(HINSTANCE instance, SettingsServices services, std::string default_cleanup_prompt)
    : impl_(std::make_shared<Impl>(instance, std::move(services), std::move(default_cleanup_prompt))) {}

SettingsWindow::~SettingsWindow() = default;

void SettingsWindow::show(const WinPreferences &current) { impl_->show(current); }
void SettingsWindow::close() { impl_->destroy(); }
bool SettingsWindow::is_open() const { return impl_->hwnd() != nullptr; }
HWND SettingsWindow::hwnd() const { return impl_->hwnd(); }
bool SettingsWindow::pre_translate(MSG *message) { return impl_->pre_translate(message); }
void SettingsWindow::set_shortcuts_editable(bool editable) { impl_->set_shortcuts_editable(editable); }
bool SettingsWindow::dark_mode_active() const { return impl_->dark(); }
void SettingsWindow::set_server_health(LVServerHealthStatus status) { impl_->set_server_health(status); }

} // namespace lemonvox::win
