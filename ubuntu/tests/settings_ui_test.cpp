#include "settings.h"
#include "embedded_lemonade.h"
#include <gsk/gsk.h>
#include <cassert>
#include <iostream>
#include <memory>
#include <string>
namespace {
struct Test {
    GtkApplication *app;
    std::unique_ptr<lemonvox::ubuntu::SettingsWindow> window;
    std::string output, page;
    LVServerHealthStatus health_status = LV_SERVER_HEALTH_CHECKING;
    int result = 1;
    int saves = 0;
    int snapshot_attempts = 0;
    bool reject_write = false;
    bool show_error = false;
    std::string appearance;
    std::string refreshed_endpoint;
    lemonvox::ubuntu::Settings saved;
};
bool has_label(GtkWidget *widget, const std::string &text) {
    if (GTK_IS_LABEL(widget) && std::string(gtk_label_get_text(GTK_LABEL(widget))) == text) return true;
    for (auto *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child))
        if (has_label(child, text)) return true;
    return false;
}
GtkWidget *find_row(GtkWidget *widget, const char *title) {
    if (ADW_IS_PREFERENCES_ROW(widget) && std::string(adw_preferences_row_get_title(ADW_PREFERENCES_ROW(widget))) == title) return widget;
    for (auto *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child))
        if (auto *found = find_row(child, title)) return found;
    return nullptr;
}
GtkWidget *find_type(GtkWidget *widget, GType type) {
    if (G_TYPE_CHECK_INSTANCE_TYPE(widget, type)) return widget;
    for (auto *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child))
        if (auto *found = find_type(child, type)) return found;
    return nullptr;
}
GtkWidget *find_button(GtkWidget *widget, const char *label) {
    if (GTK_IS_BUTTON(widget) && g_strcmp0(gtk_button_get_label(GTK_BUTTON(widget)), label) == 0) return widget;
    for (auto *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child))
        if (auto *found = find_button(child, label)) return found;
    return nullptr;
}
gboolean snapshot(gpointer data) {
    auto &test = *static_cast<Test *>(data);
    auto *windows = gtk_application_get_windows(test.app);
    assert(windows && windows->data);
    auto *window = GTK_WINDOW(windows->data);
    assert(std::string(gtk_window_get_title(window)) == "LemonVox Settings");
    auto *widget = GTK_WIDGET(window);
    const auto expected = test.health_status == LV_SERVER_HEALTH_CONNECTED ? "Existing server connected" :
        test.health_status == LV_SERVER_HEALTH_DISCONNECTED ? "Existing server unavailable" : "Existing server · Checking…";
    assert(has_label(widget, expected));
    assert(!has_label(widget, "Server required"));
    assert(!has_label(widget, "Save settings"));
    if (test.show_error)
        assert(has_label(widget, "Lemonade in use: Use an HTTP/HTTPS endpoint ending in /v1, without credentials, query or fragment."));
    auto *style = adw_style_manager_get_default();
    if (test.appearance != "auto")
        assert(static_cast<bool>(adw_style_manager_get_dark(style)) == (test.appearance == "dark"));
    assert(std::string(gtk_stack_get_visible_child_name(gtk_stack_sidebar_get_stack(GTK_STACK_SIDEBAR(find_type(widget, GTK_TYPE_STACK_SIDEBAR))))) == test.page);
    assert(has_label(widget, "Single tap modifier unavailable"));
    const int width = gtk_widget_get_width(widget), height = gtk_widget_get_height(widget);
    const int scale = gtk_widget_get_scale_factor(widget);
    if (g_getenv("GDK_SCALE")) assert(scale == std::stoi(g_getenv("GDK_SCALE")));
    std::cout << "CAPTURE page=" << test.page << " theme=" << test.appearance
              << " logical=" << width << "x" << height << " gdk_scale=" << scale << "\n";
    assert(width >= 600 && height >= 600);
    auto *paintable = gtk_widget_paintable_new(widget);
    auto *drawing = gtk_snapshot_new();
    gdk_paintable_snapshot(paintable, GDK_SNAPSHOT(drawing), width, height);
    auto *node = gtk_snapshot_free_to_node(drawing);
    // Theme/page transitions can briefly leave the paintable without a frame.
    // Retry on the timer instead of treating that compositor timing as a failure.
    if (!node) {
        g_object_unref(paintable);
        assert(++test.snapshot_attempts < 5);
        gtk_widget_queue_draw(widget);
        return G_SOURCE_CONTINUE;
    }
    auto *surface = gtk_native_get_surface(GTK_NATIVE(window));
    auto *renderer = gsk_renderer_new_for_surface(surface);
    auto *texture = gsk_renderer_render_texture(renderer, node, nullptr);
    assert(texture);
    if (!test.output.empty()) assert(gdk_texture_save_to_png(texture, test.output.c_str()));
    g_object_unref(texture); gsk_render_node_unref(node); g_object_unref(paintable);
    gsk_renderer_unrealize(renderer); g_object_unref(renderer);
    // Close flushes the latest text without waiting for its debounce timer.
    auto *prompt = GTK_TEXT_VIEW(find_type(widget, GTK_TYPE_TEXT_VIEW));
    assert(prompt);
    gtk_text_buffer_set_text(gtk_text_view_get_buffer(prompt), "Keep 42 invoices.", -1);
    gtk_window_close(window);
    assert(test.saved.cleanup_prompt == "Keep 42 invoices.");
    test.result = 0; test.window.reset();
    g_application_quit(G_APPLICATION(test.app)); return G_SOURCE_REMOVE;
}
}
int main(int argc, char **argv) {
    Test test;
    test.output = argc > 1 ? argv[1] : "";
    test.page = argc > 3 ? argv[3] : "General";
    test.show_error = argc > 5 && std::string(argv[5]) == "errors";
    if (argc > 4 && std::string(argv[4]) == "connected") test.health_status = LV_SERVER_HEALTH_CONNECTED;
    if (argc > 4 && std::string(argv[4]) == "disconnected") test.health_status = LV_SERVER_HEALTH_DISCONNECTED;
    lemonvox::ubuntu::Settings settings;
    settings.appearance = argc > 2 ? argv[2] : "auto";
    test.appearance = settings.appearance;
    // Use only synthetic selections; this harness never contacts an endpoint.
    settings.asr_model = "Whisper-Base";
    settings.cleanup_model = "Gemma-4-E4B-it-GGUF";
    lv_lemonade_configure("/proc/self/exe", "/unused");
    test.app = GTK_APPLICATION(adw_application_new("com.itomek.LemonVox.SettingsTest", G_APPLICATION_NON_UNIQUE));
    struct Start { Test *test; lemonvox::ubuntu::Settings settings; } start{&test, settings};
    g_signal_connect(test.app, "activate", G_CALLBACK(+[](GtkApplication *app, gpointer data) {
        auto &start = *static_cast<Start *>(data); auto &test = *start.test;
        lemonvox::ubuntu::apply_appearance(start.settings);
        test.window = std::make_unique<lemonvox::ubuntu::SettingsWindow>(app, start.settings,
            [&test](const auto &value, std::string &error) {
                if (test.reject_write) { error = "Simulated persistence failure"; return false; }
                test.saved = value; ++test.saves;
                lemonvox::ubuntu::apply_appearance(value); return true;
            }, [&test](const auto &endpoint) { test.refreshed_endpoint = endpoint; }, [] {}, [](const auto &) {});
        lemonvox::ProtocolModel transcription;
        transcription.id = start.settings.asr_model;
        transcription.asr = true;
        transcription.downloaded = true;
        lemonvox::ProtocolModel cleanup;
        cleanup.id = start.settings.cleanup_model;
        cleanup.cleanup = true;
        cleanup.downloaded = true;
        test.window->models({transcription, cleanup}, "Synthetic model inventory for screenshot review.");
        test.window->health(test.health_status);
        test.window->present();
        auto *windows = gtk_application_get_windows(app);
        assert(windows);
        auto *widget = GTK_WIDGET(windows->data);
        assert(test.saves == 0); // Initialization and model population never write.
        test.window->models({}, "No models");
        assert(test.saves == 0);
        test.window->models({transcription, cleanup}, "Synthetic model inventory for screenshot review.");
        assert(test.saves == 0);
        auto *endpoint = find_row(widget, "Lemonade in use");
        auto *appearance = find_row(widget, "Theme");
        auto *debug_row = find_row(widget, "Debug traces");
        assert(endpoint && appearance && debug_row);
        auto *debug = GTK_SWITCH(find_type(debug_row, GTK_TYPE_SWITCH));
        assert(debug);
        auto *switch_server = find_button(widget, "Use Built-in Lemonade");
        assert(switch_server && gtk_widget_get_visible(switch_server));
        g_signal_emit_by_name(switch_server, "clicked");
        assert(test.saved.endpoint == LV_BUILTIN_LEMONADE && test.refreshed_endpoint == LV_BUILTIN_LEMONADE);
        assert(!gtk_editable_get_editable(GTK_EDITABLE(endpoint)));
        test.window->health(LV_SERVER_HEALTH_DISCONNECTED);
        assert(has_label(widget, "Built-in Lemonade unavailable"));
        assert(find_button(widget, "Use Existing Server") == switch_server);
        g_signal_emit_by_name(switch_server, "clicked");
        assert(test.saved.endpoint == start.settings.endpoint && test.refreshed_endpoint == start.settings.endpoint);
        assert(gtk_editable_get_editable(GTK_EDITABLE(endpoint)));
        test.window->models({transcription, cleanup}, "Synthetic model inventory for screenshot review.");
        test.window->health(test.health_status);
        gtk_editable_set_text(GTK_EDITABLE(endpoint), "invalid endpoint");
        gtk_switch_set_active(debug, TRUE);
        assert(test.saved.debug && test.saved.endpoint == start.settings.endpoint);
        test.reject_write = true;
        adw_combo_row_set_selected(ADW_COMBO_ROW(appearance), 1);
        assert(test.saved.appearance == start.settings.appearance);
        test.reject_write = false;
        adw_combo_row_set_selected(ADW_COMBO_ROW(appearance), 2);
        assert(test.saved.appearance == "dark");
        adw_combo_row_set_selected(ADW_COMBO_ROW(appearance),
            start.settings.appearance == "dark" ? 2 : start.settings.appearance == "light" ? 1 : 0);
        assert(test.saved.appearance == start.settings.appearance);
        gtk_editable_set_text(GTK_EDITABLE(endpoint), test.show_error ? "invalid endpoint" : start.settings.endpoint.c_str());
        gtk_stack_set_visible_child_name(gtk_stack_sidebar_get_stack(GTK_STACK_SIDEBAR(find_type(widget, GTK_TYPE_STACK_SIDEBAR))), test.page.c_str());
        g_timeout_add(g_getenv("LEMONVOX_UI_TEST_DELAY_MS") ? std::stoi(g_getenv("LEMONVOX_UI_TEST_DELAY_MS")) : 1000, snapshot, &test);
    }), &start);
    // Screenshot filenames and appearance arguments are test-driver parameters,
    // not GApplication command-line options.
    g_application_run(G_APPLICATION(test.app), 1, argv);
    g_object_unref(test.app);
    if (test.result == 0) std::cout << "PASS: native Settings window rendered at supported default size\n";
    return test.result;
}
