#include "adapters.h"
#include "embedded_lemonade.h"
#include "settings.h"
#include "model_setup_client.h"
#include "diagnostics.h"
#include "workflow.h"
#include <gst/gst.h>
#include <memory>
#include <string>
#include <cstring>
#include <cmath>
#include <cstdio>

namespace lv = lemonvox;
namespace native = lemonvox::ubuntu;
namespace {
constexpr const char *bus_path = "/com/itomek/LemonVox";
constexpr const char *bus_interface = "com.itomek.LemonVox";
constexpr const char *bus_xml = R"XML(<node><interface name="com.itomek.LemonVox">
<method name="Toggle"/><method name="Stop"/><method name="Cancel"/><method name="ShowSettings"/>
<method name="ClearResult"/><method name="CopyLastTranscription"><arg name="text" type="s" direction="out"/></method><method name="Quit"/>
<property name="State" type="s" access="read"/><property name="Message" type="s" access="read"/>
<property name="HasLastTranscription" type="b" access="read"/><property name="Result" type="s" access="read"/><property name="Palette" type="s" access="read"/><property name="RecordingWarning" type="b" access="read"/><property name="Error" type="b" access="read"/></interface></node>)XML";
const char *phase_name(lv::WorkflowPhase phase) {
    switch (phase) {
        case lv::WorkflowPhase::idle: return "idle";
        case lv::WorkflowPhase::preparing: return "preparing";
        case lv::WorkflowPhase::recording: return "recording";
        case lv::WorkflowPhase::transcribing: return "transcribing";
        case lv::WorkflowPhase::cleaning: return "cleaning";
        case lv::WorkflowPhase::inserting: return "inserting";
    }
    return "idle";
}
class Application {
public:
    Application() : app_(ADW_APPLICATION(adw_application_new("com.itomek.LemonVox", G_APPLICATION_HANDLES_COMMAND_LINE))),
        executor_(g_main_context_default()), capture_(executor_), transport_(executor_), discovery_(executor_),
        health_transport_(executor_, native::SoupTransportOptions{8U * 1024U * 1024U, 3000}), insertion_(executor_) {
        g_signal_connect(app_, "startup", G_CALLBACK(+[](GApplication *, gpointer self) { static_cast<Application *>(self)->startup(); }), this);
        g_signal_connect(app_, "activate", G_CALLBACK(+[](GApplication *, gpointer self) { static_cast<Application *>(self)->show_settings(); }), this);
        g_signal_connect(app_, "command-line", G_CALLBACK(+[](GApplication *, GApplicationCommandLine *line, gpointer self) -> int {
            return static_cast<Application *>(self)->command_line(line);
        }), this);
        g_signal_connect(app_, "shutdown", G_CALLBACK(+[](GApplication *, gpointer self) { static_cast<Application *>(self)->shutdown(); }), this);
    }
    ~Application() { shutdown(); g_object_unref(app_); }
    int run(int argc, char **argv) { return g_application_run(G_APPLICATION(app_), argc, argv); }
private:
    void startup() {
        const auto *snap = g_getenv("SNAP");
        const auto *snap_data = g_getenv("SNAP_USER_COMMON");
        const std::string helper = std::string(snap ? snap : "") + "/usr/lib/lemonvox/lemonade/lemond";
        const std::string data = snap_data ? std::string(snap_data) + "/lemonade"
            : std::string(g_get_user_data_dir()) + "/lemonvox/lemonade";
        lv_lemonade_configure(helper.c_str(), data.c_str());
        bool has_endpoint = false;
        settings_ = store_.load(&has_endpoint);
        if (!has_endpoint && lv_lemonade_available()) {
            settings_.endpoint = lv_lemonade_first_endpoint();
            std::string error;
            store_.save(settings_, error);
        }
        native::apply_appearance(settings_); native::apply_extension_shortcuts(settings_);
        diagnostics_.set_debug(settings_.debug);
        refresh_palette();
        style_signal_ = g_signal_connect(adw_style_manager_get_default(), "notify",
            G_CALLBACK(+[](GObject *, GParamSpec *, gpointer data) {
                auto &self = *static_cast<Application *>(data);
                if (!self.palette_source_) self.palette_source_ = g_idle_add(+[](gpointer value) -> gboolean {
                    auto &app = *static_cast<Application *>(value); app.palette_source_ = 0;
                    app.refresh_palette(); app.changed(); return G_SOURCE_REMOVE;
                }, &self);
            }), this);
        if (const auto *device = g_getenv("LEMONVOX_AUDIO_DEVICE")) capture_.set_source_device(device);
        lv::WorkflowCoreCallbacks callbacks;
        callbacks.phase_changed = [this](lv::OperationId, lv::WorkflowPhase phase) {
            state_ = phase_name(phase);
            clear_recording_timers();
            if (phase == lv::WorkflowPhase::recording) {
                warning_source_ = g_timeout_add(LV_RECORDING_WARNING_SECONDS * 1000, +[](gpointer data) -> gboolean {
                    auto &self = *static_cast<Application *>(data);
                    self.warning_source_ = 0;
                    self.recording_warning_ = true;
                    self.changed();
                    return G_SOURCE_REMOVE;
                }, this);
                capture_limit_ = g_timeout_add(LV_RECORDING_LIMIT_SECONDS * 1000, +[](gpointer data) -> gboolean {
                    auto &self = *static_cast<Application *>(data);
                    self.capture_limit_ = 0;
                    self.action("Stop");
                    return G_SOURCE_REMOVE;
                }, this);
            }
            switch (phase) {
                case lv::WorkflowPhase::idle: break;
                case lv::WorkflowPhase::preparing: message_ = "Starting microphone…"; break;
                case lv::WorkflowPhase::recording: message_ = "Listening. Stop finishes; Cancel discards."; break;
                case lv::WorkflowPhase::transcribing: message_ = "Transcribing…"; break;
                case lv::WorkflowPhase::cleaning: message_ = "Cleaning up…"; break;
                case lv::WorkflowPhase::inserting: message_ = "Preparing result…"; break;
            }
            changed();
        };
        callbacks.text_ready = [this](lv::OperationId, std::string text) {
            result_ = std::move(text);
            if (result_expiry_) g_source_remove(result_expiry_);
            result_expiry_ = g_timeout_add_seconds(300, +[](gpointer data) -> gboolean {
                auto &self = *static_cast<Application *>(data); self.result_expiry_ = 0;
                self.result_.clear(); self.message_ = "Result expired. Start a new dictation."; self.changed(); return G_SOURCE_REMOVE;
            }, this);
        };
        callbacks.completed = [this](lv::OperationId, lv::WorkflowOutcome outcome) {
            error_ = false;
            message_ = outcome.kind == lv::WorkflowOutcomeKind::copy_fallback ?
                "Delivering transcript. Copy is available if paste cannot be sent." : "Done.";
            changed();
        };
        callbacks.failed = [this](lv::OperationId, lv::WorkflowFailure failure) {
            result_.clear(); error_ = true;
            if (failure.source == lv::WorkflowFailureSource::protocol) {
                switch (failure.protocol_status) {
                    case LV_PROTOCOL_CONFIGURATION: message_ = "Set a server endpoint and both models in Settings."; break;
                    case LV_PROTOCOL_MODEL_UNAVAILABLE: message_ = "Selected models are unavailable. Refresh models in Settings."; break;
                    case LV_PROTOCOL_EMPTY_TRANSCRIPT: message_ = "No speech was recognized. Try another recording."; break;
                    case LV_PROTOCOL_EMPTY_CLEANUP: message_ = "Cleanup returned no text. Check the cleanup model and try again."; break;
                    default: message_ = "Lemonade could not process this recording. Check the server and models, then try again."; break;
                }
            } else if (failure.adapter_error == lv::AdapterError::timeout) {
                message_ = "Server request timed out; try again or choose a faster model.";
            } else if (failure.adapter_error == lv::AdapterError::unavailable || failure.adapter_error == lv::AdapterError::invalid_input) {
                message_ = "Audio capture is unavailable or empty. Check the input device and microphone access.";
            } else message_ = "Could not reach Lemonade. Check the server and endpoint, then try again.";
            changed();
        };
        core_ = std::make_unique<lv::WorkflowCore>(capture_, transport_, insertion_, diagnostics_, std::move(callbacks));
        auto *bus = g_application_get_dbus_connection(G_APPLICATION(app_));
        GError *error = nullptr;
        node_ = g_dbus_node_info_new_for_xml(bus_xml, &error);
        if (node_ && bus) {
            static const GDBusInterfaceVTable table = {
                +[](GDBusConnection *, const gchar *, const gchar *, const gchar *, const gchar *method, GVariant *, GDBusMethodInvocation *invocation, gpointer data) {
                    auto &self = *static_cast<Application *>(data);
                    const std::string command = method;
                    if (command == "CopyLastTranscription") {
                        const auto text = self.core_ && self.core_->phase() != lv::WorkflowPhase::inserting
                            ? self.core_->last_transcription() : std::string{};
                        g_dbus_method_invocation_return_value(invocation, g_variant_new("(s)", text.c_str()));
                        return;
                    }
                    // Reply before Quit can tear down the exported object.
                    g_dbus_method_invocation_return_value(invocation, nullptr);
                    self.action(command);
                },
                +[](GDBusConnection *, const gchar *, const gchar *, const gchar *, const gchar *name, GError **, gpointer data) -> GVariant * {
                    auto &self = *static_cast<Application *>(data);
                    if (std::strcmp(name, "HasLastTranscription") == 0) return g_variant_new_boolean(self.core_ && !self.core_->last_transcription().empty());
                    if (std::strcmp(name, "RecordingWarning") == 0) return g_variant_new_boolean(self.recording_warning_);
                    if (std::strcmp(name, "Error") == 0) return g_variant_new_boolean(self.error_);
                    return g_variant_new_string(std::strcmp(name, "State") == 0 ? self.state_.c_str() :
                        std::strcmp(name, "Message") == 0 ? self.message_.c_str() :
                        std::strcmp(name, "Palette") == 0 ? self.palette_.c_str() : self.result_.c_str());
                }, nullptr, {nullptr}
            };
            registration_ = g_dbus_connection_register_object(bus, bus_path, node_->interfaces[0], &table, this, nullptr, &error);
        }
        if (error) { g_warning("LemonVox service registration failed"); g_clear_error(&error); }
        lv_server_health_init(&health_);
        health_source_ = g_timeout_add_seconds(1, +[](gpointer data) -> gboolean {
            static_cast<Application *>(data)->poll_health(); return G_SOURCE_CONTINUE;
        }, this);
        poll_health();
        g_application_hold(G_APPLICATION(app_));
    }
    int command_line(GApplicationCommandLine *line) {
        gint count = 0; auto **args = g_application_command_line_get_arguments(line, &count);
        std::string command = "ShowSettings";
        for (int i = 1; i < count; ++i) {
            if (std::strcmp(args[i], "--service") == 0) command.clear();
            else if (std::strcmp(args[i], "--settings") == 0) command = "ShowSettings";
            else if (std::strcmp(args[i], "--toggle") == 0) command = "Toggle";
            else if (std::strcmp(args[i], "--stop") == 0) command = "Stop";
            else if (std::strcmp(args[i], "--cancel") == 0) command = "Cancel";
            else if (std::strcmp(args[i], "--quit") == 0) command = "Quit";
            else if (std::strcmp(args[i], "--version") == 0) {
#ifdef LEMONVOX_VERSION
                g_application_command_line_print(line, "LemonVox %s\n", LEMONVOX_VERSION);
#else
                g_application_command_line_print(line, "LemonVox development\n");
#endif
                if (!g_application_command_line_get_is_remote(line)) g_application_quit(G_APPLICATION(app_));
                g_strfreev(args); return 0;
            } else {
                g_application_command_line_printerr(line, "Unknown option: %s\n", args[i]);
                if (!g_application_command_line_get_is_remote(line)) g_application_quit(G_APPLICATION(app_));
                g_strfreev(args); return 2;
            }
        }
        g_strfreev(args); if (!command.empty()) action(command); return 0;
    }
    void action(const std::string &command) {
        if (!core_) return;
        if (command == "ShowSettings") { show_settings(); return; }
        if (command == "Quit") { core_->cancel(); g_application_quit(G_APPLICATION(app_)); return; }
        if (command == "ClearResult") { error_ = false; clear_result(); message_ = "Done."; changed(); return; }
        if (command == "CopyLastTranscription") {
            const auto &text = core_->last_transcription();
            auto *display = gdk_display_get_default();
            if (!text.empty() && display && core_->phase() != lv::WorkflowPhase::inserting) {
                gdk_clipboard_set_text(gdk_display_get_clipboard(display), text.c_str());
                message_ = "Copied. Paste into your field."; changed();
            }
            return;
        }
        if (command == "Copy") {
            if (!result_.empty()) {
                auto *display = gdk_display_get_default();
                if (display) { gdk_clipboard_set_text(gdk_display_get_clipboard(display), result_.c_str()); clear_result(); message_ = "Copied. Paste into your field."; changed(); }
            }
            return;
        }
        if (command == "Cancel") {
            core_->cancel(); error_ = false; clear_result(); message_ = "Canceled. Ready for a new recording."; changed(); return;
        }
        if (command == "Stop" || (command == "Toggle" && core_->phase() == lv::WorkflowPhase::recording)) {
            auto *uuid = g_uuid_string_random(); core_->stop(uuid); g_free(uuid); return;
        }
        if (command == "Toggle" && core_->phase() == lv::WorkflowPhase::idle) {
            error_ = false; clear_result();
            lv::WorkflowConfig config;
            config.preferences = {settings_.endpoint, settings_.asr_model, settings_.cleanup_model, settings_.cleanup_prompt, false};
            config.preferences.cleanup_backend = static_cast<std::uint8_t>(settings_.cleanup_backend);
            config.preferences.cleanup_thinking = static_cast<std::uint8_t>(settings_.cleanup_thinking);
            native::endpoint_facts(settings_.endpoint, config.endpoint);
            core_->start(std::move(config));
        }
    }
    void clear_result() {
        if (result_expiry_) { g_source_remove(result_expiry_); result_expiry_ = 0; }
        result_.clear();
    }
    void refresh_palette() {
        // Read native libadwaita semantic colors; never invent a private palette.
        // These supported GTK4 APIs are deprecated in newer GTK, but are the
        // available named-color bridge on the Ubuntu 24.04 baseline.
        G_GNUC_BEGIN_IGNORE_DEPRECATIONS
        auto *widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
        g_object_ref_sink(widget);
        auto *context = gtk_widget_get_style_context(widget);
        std::string palette;
        for (const char *name : {"window_bg_color", "window_fg_color", "card_bg_color", "card_fg_color"}) {
            GdkRGBA color {};
            if (!gtk_style_context_lookup_color(context, name, &color)) { palette.clear(); break; }
            char hex[10];
            auto channel = [](float value) { return static_cast<unsigned>(std::lround(std::fmax(0.0, std::fmin(1.0, static_cast<double>(value))) * 255.0)); };
            std::snprintf(hex, sizeof(hex), "#%02x%02x%02x%02x", channel(color.red), channel(color.green), channel(color.blue), channel(color.alpha));
            if (!palette.empty()) palette += ' ';
            palette += hex;
        }
        palette_ = std::move(palette); g_object_unref(widget);
        G_GNUC_END_IGNORE_DEPRECATIONS
    }
    void changed() {
        auto *bus = g_application_get_dbus_connection(G_APPLICATION(app_));
        if (bus && registration_) {
            GVariantBuilder properties; g_variant_builder_init(&properties, G_VARIANT_TYPE("a{sv}"));
            g_variant_builder_add(&properties, "{sv}", "State", g_variant_new_string(state_.c_str()));
            g_variant_builder_add(&properties, "{sv}", "Message", g_variant_new_string(message_.c_str()));
            g_variant_builder_add(&properties, "{sv}", "HasLastTranscription", g_variant_new_boolean(core_ && !core_->last_transcription().empty()));
            g_variant_builder_add(&properties, "{sv}", "Result", g_variant_new_string(result_.c_str()));
            g_variant_builder_add(&properties, "{sv}", "Palette", g_variant_new_string(palette_.c_str()));
            g_variant_builder_add(&properties, "{sv}", "RecordingWarning", g_variant_new_boolean(recording_warning_));
            g_variant_builder_add(&properties, "{sv}", "Error", g_variant_new_boolean(error_));
            g_dbus_connection_emit_signal(bus, nullptr, bus_path, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                g_variant_new("(sa{sv}as)", bus_interface, &properties, nullptr), nullptr);
        }
        if (window_) window_->state(message_, state_ == "recording", state_ != "idle", !result_.empty(), core_ && !core_->last_transcription().empty() && core_->phase() != lv::WorkflowPhase::inserting);
    }
    void show_settings() {
        if (!window_) {
            window_ = std::make_unique<native::SettingsWindow>(GTK_APPLICATION(app_), settings_,
                [this](const native::Settings &value, std::string &error) {
                    if (!native::endpoint_is_valid(value.endpoint)) { error = "Use an HTTP/HTTPS endpoint ending in /v1, without credentials, query or fragment."; return false; }
                    const bool shortcuts_changed = settings_.toggle_shortcut != value.toggle_shortcut || settings_.cancel_shortcut != value.cancel_shortcut;
                    if (shortcuts_changed && state_ != "idle") {
                        error = "Finish dictation before changing shortcuts. The existing shortcuts were kept."; return false;
                    }
                    if (!native::persist_settings_change(settings_, value,
                        [this](const native::Settings &candidate, std::string &message) { return store_.save(candidate, message); },
                        native::apply_verified_extension_shortcuts, error)) {
                        if (shortcuts_changed) native::apply_extension_shortcuts(settings_);
                        return false;
                    }
                    const bool endpoint_changed = settings_.endpoint != value.endpoint;
                    settings_ = value; diagnostics_.set_debug(settings_.debug);
                    if (endpoint_changed) {
                        health_transport_.cancel(health_.active_request);
                        lv_server_health_reset(&health_);
                        poll_health();
                    }
                    native::apply_appearance(settings_); native::apply_extension_shortcuts(settings_);
                    refresh_palette(); changed(); return true;
                }, [this](const std::string &endpoint) { refresh(endpoint); }, [this]() {
                    if (!g_file_test(diagnostics_.path().c_str(), G_FILE_TEST_EXISTS)) {
                        window_->notice("No log has been recorded yet. Errors will create a private log."); return;
                    }
                    auto *file = g_file_new_for_path(diagnostics_.path().c_str());
                    auto *uri = g_file_get_uri(file);
                    g_app_info_launch_default_for_uri_async(uri, nullptr, nullptr, nullptr, nullptr);
                    g_free(uri); g_object_unref(file);
                }, [this](const std::string &name) { action(name); },
                [this](const std::string &endpoint, const std::string &id, bool asr) {
                    lv::ProtocolEndpointFacts facts;
                    if (!setup_ || !native::endpoint_facts(endpoint, facts) || facts.canonical_base_url != setup_->snapshot().endpoint) {
                        window_->setup_status("Server endpoint changed. Refresh models before setup.", false); return;
                    }
                    if (setup_) setup_->install(id, asr ? LV_MODEL_ASR : LV_MODEL_CLEANUP, true);
                }, [this] { if (setup_) setup_->cancel(); });
            refresh(settings_.endpoint);
        }
        window_->health(health_.status);
        changed(); window_->present();
    }
    static double health_now() { return static_cast<double>(g_get_monotonic_time()) / G_USEC_PER_SEC; }
    void poll_health() {
        if (shutdown_) return;
        const auto old_status = health_.status;
        const auto previous = health_.active_request;
        const auto token = lv_server_health_begin(&health_, health_now());
        // The core invalidates an expired token before another request is due.
        if (previous && !health_.active_request) health_transport_.cancel(previous);
        if (window_ && old_status != health_.status) window_->health(health_.status);
        if (!token) return;
        lv::ProtocolConfiguration config; native::endpoint_facts(settings_.endpoint, config.endpoint);
        lv::TransportRequest request;
        if (lv::Protocol::make_models_request(config, request) != LV_PROTOCOL_OK) {
            lv_server_health_complete(&health_, token, health_now(), 0, 0, {nullptr, 0});
            if (window_) window_->health(health_.status);
            return;
        }
        request.timeout_ms = 3000;
        health_transport_.send(token, std::move(request), [this, token](lv::OperationId id, lv::TransportResponse response) {
            if (shutdown_ || id != token) return;
            const auto before = health_.status;
            if (lv_server_health_complete(&health_, token, health_now(), response.error == lv::AdapterError::none,
                response.status, {response.bytes.data(), response.bytes.size()}) && window_ && before != health_.status)
                window_->health(health_.status);
        });
    }
    void refresh(const std::string &endpoint) {
        if (!setup_) {
            setup_ = std::make_unique<lv::ModelSetupClient>(discovery_, [](unsigned delay, std::function<void()> done) {
                auto *callback = new std::function<void()>(std::move(done));
                g_timeout_add_full(G_PRIORITY_DEFAULT, delay, +[](gpointer value) -> gboolean {
                    (*static_cast<std::function<void()> *>(value))(); return G_SOURCE_REMOVE;
                }, callback, +[](gpointer value) { delete static_cast<std::function<void()> *>(value); });
            }, [this](lv::ModelSetupClient::Snapshot view) {
                if (!window_ || shutdown_) return;
                window_->models(std::move(view.catalog.models), view.message, view.management_supported, view.endpoint, view.available);
                window_->setup_status(view.message, view.active, view.installed_id, view.installed_purpose == LV_MODEL_ASR);
            });
        }
        lv::ProtocolConfiguration config; native::endpoint_facts(endpoint, config.endpoint);
        setup_->refresh(std::move(config));
    }
    void clear_recording_timers() {
        if (warning_source_) { g_source_remove(warning_source_); warning_source_ = 0; }
        if (capture_limit_) { g_source_remove(capture_limit_); capture_limit_ = 0; }
        recording_warning_ = false;
    }
    void shutdown() {
        if (shutdown_) return;
        shutdown_ = true;
        clear_recording_timers();
        if (core_) core_->shutdown();
        if (health_source_) { g_source_remove(health_source_); health_source_ = 0; }
        health_transport_.shutdown(); lv_server_health_reset(&health_);
        setup_.reset(); discovery_.shutdown(); clear_result();
        lv_lemonade_shutdown();
        if (palette_source_) { g_source_remove(palette_source_); palette_source_ = 0; }
        if (style_signal_) { g_signal_handler_disconnect(adw_style_manager_get_default(), style_signal_); style_signal_ = 0; }
        if (registration_) {
            auto *bus = g_application_get_dbus_connection(G_APPLICATION(app_));
            if (bus) g_dbus_connection_unregister_object(bus, registration_);
            registration_ = 0;
        }
        window_.reset(); core_.reset();
        if (node_) { g_dbus_node_info_unref(node_); node_ = nullptr; }
    }
    AdwApplication *app_;
    native::GlibExecutor executor_;
    native::PipeWireCaptureAdapter capture_;
    native::SoupByteTransport transport_, discovery_, health_transport_;
    LVServerHealth health_{};
    guint health_source_ = 0;
    native::ManualCopyInsertionAdapter insertion_;
    native::PrivateDiagnostics diagnostics_;
    native::SettingsStore store_;
    native::Settings settings_;
    std::unique_ptr<lv::WorkflowCore> core_;
    std::unique_ptr<lv::ModelSetupClient> setup_;
    std::unique_ptr<native::SettingsWindow> window_;
    GDBusNodeInfo *node_ = nullptr;
    bool recording_warning_ = false;
    guint warning_source_ = 0, capture_limit_ = 0;
    guint registration_ = 0, result_expiry_ = 0, palette_source_ = 0;
    gulong style_signal_ = 0;
    bool shutdown_ = false, error_ = false;
    std::string state_ = "idle", message_ = "Ready. Start dictation with the Shell extension or Settings.", result_, palette_;
};
}
int main(int argc, char **argv) {
    if (argc == 2 && std::strcmp(argv[1], "--version") == 0) {
#ifdef LEMONVOX_VERSION
        std::printf("LemonVox %s (build %s)\n", LEMONVOX_VERSION, LEMONVOX_BUILD);
#else
        std::printf("LemonVox development\n");
#endif
        return 0;
    }
    gst_init(nullptr, nullptr);
    Application app; return app.run(argc, argv);
}
