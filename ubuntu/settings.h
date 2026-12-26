#pragma once
#include <adwaita.h>
#include "protocol.h"
#include <functional>
#include <string>
#include <vector>
#include <map>
#include <set>
namespace lemonvox::ubuntu {
struct Settings {
    std::string endpoint = "http://127.0.0.1:13305/v1";
    std::string asr_model;
    std::string cleanup_model;
    std::string cleanup_prompt = lv_cleanup_default_prompt();
    std::string appearance = "auto";
    std::string toggle_shortcut = "<Control><Alt>space";
    std::string cancel_shortcut = "<Control><Super>Escape";
    bool debug = false;
    // New settings explicitly target the factory Lemonade server. Legacy files
    // without a backend marker are loaded as generic for compatibility.
    LVCleanupBackend cleanup_backend = LV_CLEANUP_BACKEND_LEMONADE;
    LVCleanupThinking cleanup_thinking = LV_CLEANUP_THINKING_DISABLED;
};
class SettingsStore {
public:
    explicit SettingsStore(std::string path = {});
    Settings load(bool *has_endpoint = nullptr) const;
    bool save(const Settings &, std::string &error) const;
    const std::string &path() const { return path_; }
    static bool valid_shortcuts(const Settings &);
private: std::string path_;
};
void apply_appearance(const Settings &);
void apply_extension_shortcuts(const Settings &);
bool apply_verified_extension_shortcuts(const Settings &candidate, std::string &error);
using SettingsWrite = std::function<bool(const Settings &, std::string &)>;
bool persist_settings_change(const Settings &saved, const Settings &candidate,
    const SettingsWrite &persist, const SettingsWrite &bind, std::string &error);
class SettingsWindow {
public:
    using Save = std::function<bool(const Settings &, std::string &)>;
    using Install = std::function<void(const std::string &, const std::string &, bool)>;
    using Refresh = std::function<void(const std::string &)>;
    SettingsWindow(GtkApplication *, Settings, Save, Refresh, std::function<void()> open_log, std::function<void(const std::string &)> control, Install install = {}, std::function<void()> cancel_install = {});
    ~SettingsWindow();
    void present();
    void health(LVServerHealthStatus);
    void notice(const std::string &text) { status(text); }
    void state(const std::string &, bool recording, bool active, bool has_result, bool has_last_transcription = false);
    void models(std::vector<ProtocolModel>, const std::string &status, bool installation_supported = false, const std::string &catalog_endpoint = {}, bool server_available = true);
    void setup_status(const std::string &, bool active, const std::string &installed = {}, bool asr = false);
private:
    void queue_save(GObject *, bool immediate);
    void flush();
    void save_field(GObject *);
    void watch(GObject *, const char *, AdwPreferencesGroup *, GtkWidget *focus = nullptr);
    static void refresh_clicked(GtkButton *, gpointer);
    void install(bool asr);
    Settings read() const;
    void status(const std::string &);
    GtkWindow *window_ = nullptr;
    GtkButton *switch_server_ = nullptr;
    std::string external_endpoint_;
    LVServerHealthStatus server_health_ = LV_SERVER_HEALTH_CHECKING;
    void update_server_choice();
    AdwEntryRow *endpoint_ = nullptr, *toggle_ = nullptr, *cancel_ = nullptr;
    AdwComboRow *asr_ = nullptr, *cleanup_ = nullptr, *appearance_ = nullptr, *execution_ = nullptr;
    GtkTextView *prompt_ = nullptr;
    GtkSwitch *debug_ = nullptr;
    GtkLabel *state_ = nullptr;
    std::vector<GtkLabel *> status_labels_;
    AdwActionRow *health_row_ = nullptr;
    GtkImage *health_icon_ = nullptr;
    GtkButton *start_ = nullptr, *stop_ = nullptr, *cancel_button_ = nullptr, *copy_ = nullptr;
    bool populating_ = true;
    guint save_source_ = 0;
    std::set<GObject *> pending_;
    std::map<GObject *, GtkLabel *> errors_;
    Settings settings_;
    Save save_;
    Refresh refresh_;
    Install install_;
    std::function<void()> cancel_install_;
    GtkButton *install_asr_ = nullptr, *install_cleanup_ = nullptr, *cancel_install_button_ = nullptr;
    bool setup_active_ = false, installation_supported_ = false, server_available_ = false;
    std::vector<ProtocolModel> inventory_;
    std::string catalog_endpoint_;
    std::vector<std::string> asr_ids_, cleanup_ids_;
};
}
