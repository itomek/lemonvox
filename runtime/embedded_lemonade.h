#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#define LV_BUILTIN_LEMONADE "Built-in Lemonade"
#define LV_BUILTIN_BASE "http://lemonade.lemonvox.invalid/v1"
#define LV_DEFAULT_LEMONADE "http://127.0.0.1:13305/v1"
#define LV_LEMONADE_KEY_SIZE 33

// The application calls configure once before enabling health checks or dictation.
void lv_lemonade_configure(const char *executable, const char *data_directory);
int lv_lemonade_available(void);
const char *lv_lemonade_first_endpoint(void);
// Returns the port of the authenticated helper, or zero if startup failed.
int lv_lemonade_connect(char key[LV_LEMONADE_KEY_SIZE]);
void lv_lemonade_shutdown(void);

#ifdef __cplusplus
}

#include "adapters.h"
#include <string_view>

namespace lemonvox {
inline bool route_builtin_lemonade(TransportRequest &request) {
    constexpr std::string_view base = LV_BUILTIN_BASE;
    if (request.url.compare(0, base.size(), base) != 0 ||
        (request.url.size() != base.size() && request.url[base.size()] != '/' &&
         request.url[base.size()] != '?')) return true;
    char key[LV_LEMONADE_KEY_SIZE];
    const int port = lv_lemonade_connect(key);
    if (!port) return false;
    request.url.replace(0, base.size(), "http://127.0.0.1:" + std::to_string(port) + "/v1");
    request.headers.push_back({"Authorization", std::string("Bearer ") + key});
    return true;
}
}
#endif
