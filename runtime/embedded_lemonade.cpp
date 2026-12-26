#include "embedded_lemonade.h"
#include "yyjson.h"

#include <chrono>
#include <cstring>
#include <cwchar>
#include <cerrno>
#include <filesystem>
#include <mutex>
#include <random>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <winhttp.h>
#else
#include <curl/curl.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;
#endif

namespace {
using namespace std::chrono_literals;
namespace fs = std::filesystem;

constexpr int shared_port = 13305;
constexpr auto health_path = "/v1/health";
constexpr size_t max_probe_body = 64 * 1024;

struct Runtime {
    fs::path executable, data;
    std::string key;
    int port = 0;
    bool ready = false;
    bool closing = false;
    std::chrono::steady_clock::time_point next_launch{};
#ifdef _WIN32
    HANDLE process = nullptr;
    HANDLE job = nullptr;
#else
    pid_t process = -1;
    int parent_pipe = -1;
#endif
    std::mutex mutex;
};

Runtime runtime;

#ifdef _WIN32
using NativeString = std::wstring;
#else
using NativeString = std::string;
#endif

NativeString native(const std::string &text) { return fs::u8path(text).native(); }

bool private_environment(const NativeString &value) {
#ifdef _WIN32
    return _wcsnicmp(value.c_str(), L"LEMONADE_", 9) == 0 ||
           _wcsnicmp(value.c_str(), L"HF_HUB_CACHE=", 13) == 0;
#else
    return value.compare(0, 9, "LEMONADE_") == 0 || value.compare(0, 13, "HF_HUB_CACHE=") == 0;
#endif
}

std::vector<NativeString> child_environment() {
    std::vector<NativeString> result;
#ifdef _WIN32
    auto *environment = GetEnvironmentStringsW();
    if (environment) {
        for (auto *entry = environment; *entry; entry += std::wcslen(entry) + 1)
            if (!private_environment(entry)) result.emplace_back(entry);
        FreeEnvironmentStringsW(environment);
    }
#else
    for (auto **entry = environ; *entry; ++entry)
        if (!private_environment(*entry)) result.emplace_back(*entry);
#endif
    result.push_back(native("LEMONADE_API_KEY=" + runtime.key));
    result.push_back(native("HF_HUB_CACHE=") + (runtime.data / "models").native());
    return result;
}

#ifdef _WIN32
struct HttpHandle {
    HINTERNET handle;
    ~HttpHandle() { if (handle) WinHttpCloseHandle(handle); }
};

std::string local_request(int port, const char *path, const std::string &key, bool post = false) {
    const HttpHandle session{WinHttpOpen(L"LemonVox", WINHTTP_ACCESS_TYPE_NO_PROXY,
        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0)};
    if (!session.handle || !WinHttpSetTimeouts(session.handle, 350, 350, 350, 350)) return {};
    const HttpHandle connection{WinHttpConnect(session.handle, L"127.0.0.1", static_cast<INTERNET_PORT>(port), 0)};
    if (!connection.handle) return {};
    const HttpHandle request{WinHttpOpenRequest(connection.handle, post ? L"POST" : L"GET",
        native(path).c_str(), nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0)};
    DWORD disabled = WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_AUTHENTICATION;
    if (!request.handle || !WinHttpSetOption(request.handle, WINHTTP_OPTION_DISABLE_FEATURE, &disabled, sizeof(disabled))) return {};
    const auto header = key.empty() ? std::wstring{} : native("Authorization: Bearer " + key);
    if (!WinHttpSendRequest(request.handle, header.empty() ? nullptr : header.c_str(),
            static_cast<DWORD>(header.size()), nullptr, 0, 0, 0) || !WinHttpReceiveResponse(request.handle, nullptr)) return {};
    DWORD status = 0, length = sizeof(status);
    if (!WinHttpQueryHeaders(request.handle, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
        WINHTTP_HEADER_NAME_BY_INDEX, &status, &length, WINHTTP_NO_HEADER_INDEX) || status != 200) return {};
    std::string body;
    char bytes[4096];
    DWORD count = 0;
    const auto deadline = std::chrono::steady_clock::now() + 350ms;
    do {
        if (!WinHttpReadData(request.handle, bytes, sizeof(bytes), &count) ||
            count > max_probe_body - body.size() || std::chrono::steady_clock::now() > deadline) return {};
        body.append(bytes, count);
    } while (count);
    return body;
}

bool start_child() {
    const auto quote = [](const fs::path &path) { return L"\"" + path.native() + L"\""; };
    auto command = quote(runtime.executable) + L" " + quote(runtime.data) + L" " + quote(runtime.data) +
        L" --host 127.0.0.1 --no-broadcast --log-file disabled --port " + std::to_wstring(runtime.port);
    auto environment = child_environment();
    std::wstring block;
    for (const auto &entry : environment) { block += entry; block += L'\0'; }
    block += L'\0';
    runtime.job = CreateJobObjectW(nullptr, nullptr);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION process{};
    if (!runtime.job || !SetInformationJobObject(runtime.job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) ||
        !CreateProcessW(runtime.executable.c_str(), command.data(), nullptr, nullptr, FALSE,
            CREATE_NO_WINDOW | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT, block.data(),
            runtime.data.c_str(), &startup, &process)) return false;
    const bool started = AssignProcessToJobObject(runtime.job, process.hProcess) && ResumeThread(process.hThread) != DWORD(-1);
    if (!started) TerminateProcess(process.hProcess, 1);
    runtime.process = process.hProcess;
    CloseHandle(process.hThread);
    return started;
}

bool child_running() { return runtime.process && WaitForSingleObject(runtime.process, 0) == WAIT_TIMEOUT; }

void stop_child() {
    if (runtime.process && runtime.ready) WaitForSingleObject(runtime.process, 1000);
    if (runtime.job) CloseHandle(runtime.job);
    if (runtime.process) CloseHandle(runtime.process);
    runtime.job = nullptr;
    runtime.process = nullptr;
}
#else
std::string local_request(int port, const char *path, const std::string &key, bool post = false) {
    static const bool initialized = curl_global_init(CURL_GLOBAL_DEFAULT) == CURLE_OK;
    auto *curl = initialized ? curl_easy_init() : nullptr;
    if (!curl) return {};
    const auto url = "http://127.0.0.1:" + std::to_string(port) + path;
    curl_slist *headers = key.empty() ? nullptr : curl_slist_append(nullptr, ("Authorization: Bearer " + key).c_str());
    std::string body;
    curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
    curl_easy_setopt(curl, CURLOPT_PROXY, "");
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, 350L);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &body);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, +[](char *data, size_t size, size_t count, void *target) -> size_t {
        auto &out = *static_cast<std::string *>(target);
        if (size * count > max_probe_body - out.size()) return 0;
        out.append(data, size * count);
        return size * count;
    });
    if (post) curl_easy_setopt(curl, CURLOPT_POSTFIELDS, "");
    long status = 0;
    const bool ok = curl_easy_perform(curl) == CURLE_OK &&
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status) == CURLE_OK && status == 200;
    curl_easy_cleanup(curl);
    curl_slist_free_all(headers);
    return ok ? body : std::string{};
}

bool start_child() {
    auto environment = child_environment();
    std::vector<char *> env;
    for (auto &entry : environment) env.push_back(entry.data());
    env.push_back(nullptr);
    // The supervisor owns a new process group, including inference backends.
    // EOF on the lifetime pipe also arrives when the app is force-quit.
    const char *supervise = R"(
exec 3<&0
"$@" </dev/null 3<&- &
server=$!
(
    IFS= read -r line
    kill -TERM "$server" 2>/dev/null || exit 0
    sleep 5
    kill -KILL 0
) <&3 3<&- &
exec 0<&- 3<&-
wait "$server"
kill -KILL 0
)";
    std::vector<std::string> arguments{"/bin/sh", "-c", supervise, "lemonvox-lemonade",
        runtime.executable.native(), runtime.data.native(), runtime.data.native(),
        "--host", "127.0.0.1", "--no-broadcast", "--log-file", "disabled", "--port", std::to_string(runtime.port)};
    std::vector<char *> argv;
    for (auto &argument : arguments) argv.push_back(argument.data());
    argv.push_back(nullptr);

    int lifetime[2];
    if (pipe(lifetime) != 0) return false;
    const bool close_on_exec = fcntl(lifetime[1], F_SETFD, FD_CLOEXEC) == 0;
    posix_spawn_file_actions_t actions;
    int result = -1;
    if (close_on_exec && !posix_spawn_file_actions_init(&actions)) {
        const bool redirected = !posix_spawn_file_actions_adddup2(&actions, lifetime[0], STDIN_FILENO) &&
            (lifetime[0] == STDIN_FILENO || !posix_spawn_file_actions_addclose(&actions, lifetime[0])) &&
            !posix_spawn_file_actions_addclose(&actions, lifetime[1]) &&
            !posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) &&
            !posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);
        posix_spawnattr_t attributes;
        if (redirected && !posix_spawnattr_init(&attributes)) {
            if (!posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP) &&
                !posix_spawnattr_setpgroup(&attributes, 0)) {
                result = posix_spawn(&runtime.process, "/bin/sh", &actions, &attributes, argv.data(), env.data());
            }
            posix_spawnattr_destroy(&attributes);
        }
        posix_spawn_file_actions_destroy(&actions);
    }
    close(lifetime[0]);
    if (result != 0) {
        close(lifetime[1]);
        runtime.process = -1;
        return false;
    }
    runtime.parent_pipe = lifetime[1];
    return true;
}

bool child_running() {
    if (runtime.process <= 0) return false;
    const auto result = waitpid(runtime.process, nullptr, WNOHANG);
    if (result == runtime.process || (result < 0 && errno == ECHILD)) runtime.process = -1;
    return runtime.process > 0;
}

void stop_child() {
    const auto wait_for_exit = [] {
        const auto deadline = std::chrono::steady_clock::now() + 1s;
        while (child_running() && std::chrono::steady_clock::now() < deadline) std::this_thread::sleep_for(20ms);
    };
    if (runtime.ready) wait_for_exit();
    if (runtime.parent_pipe >= 0) {
        close(runtime.parent_pipe);
        runtime.parent_pipe = -1;
    }
    wait_for_exit();
}
#endif

bool is_lemonade(const std::string &body) {
    auto *json = yyjson_read(body.data(), body.size(), 0);
    if (!json) return false;
    const auto *root = yyjson_doc_get_root(json);
    const auto *status = yyjson_get_str(yyjson_obj_get(root, "status"));
    const auto *version = yyjson_get_str(yyjson_obj_get(root, "version"));
    const bool compatible = status && std::strcmp(status, "ok") == 0 && version && *version &&
        yyjson_is_arr(yyjson_obj_get(root, "all_models_loaded")) && yyjson_is_obj(yyjson_obj_get(root, "max_models"));
    yyjson_doc_free(json);
    return compatible;
}

std::string random_key() {
    std::random_device random;
    std::string key;
    constexpr char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < LV_LEMONADE_KEY_SIZE - 1; ++i) key += hex[random() & 15];
    return key;
}
}

void lv_lemonade_configure(const char *executable, const char *data_directory) {
    runtime.executable = fs::u8path(executable);
    runtime.data = fs::u8path(data_directory);
}

int lv_lemonade_available() {
    std::error_code error;
    return !runtime.data.empty() && fs::is_regular_file(runtime.executable, error);
}

const char *lv_lemonade_first_endpoint() {
    if (lv_lemonade_available() && !is_lemonade(local_request(shared_port, health_path, {})))
        return LV_BUILTIN_LEMONADE;
    return LV_DEFAULT_LEMONADE;
}

int lv_lemonade_connect(char key[LV_LEMONADE_KEY_SIZE]) {
    std::lock_guard<std::mutex> lock(runtime.mutex);
    if (runtime.closing || !lv_lemonade_available()) return 0;
    if (!child_running()) {
        stop_child();
        runtime.ready = false;
        const auto now = std::chrono::steady_clock::now();
        if (now < runtime.next_launch) return 0;
        runtime.next_launch = now + 3s;
        std::error_code error;
        fs::create_directories(runtime.data, error);
        if (error) return 0;
        runtime.key = random_key();
        runtime.port = 49152 + std::stoi(runtime.key.substr(0, 4), nullptr, 16) % 16384;
        if (!start_child()) { stop_child(); return 0; }
    }
    if (!runtime.ready) {
        const auto deadline = std::chrono::steady_clock::now() + 1500ms;
        while (child_running() && std::chrono::steady_clock::now() < deadline) {
            if (is_lemonade(local_request(runtime.port, health_path, runtime.key))) {
                // Confirm that a port collision cannot forward dictation to an unrelated server.
                runtime.ready = local_request(runtime.port, health_path, {}).empty();
                break;
            }
            std::this_thread::sleep_for(45ms);
        }
    }
    if (!runtime.ready) return 0;
    std::memcpy(key, runtime.key.c_str(), LV_LEMONADE_KEY_SIZE);
    return runtime.port;
}

void lv_lemonade_shutdown() {
    std::lock_guard<std::mutex> lock(runtime.mutex);
    runtime.closing = true;
    if (child_running() && runtime.ready) local_request(runtime.port, "/internal/shutdown", runtime.key, true);
    stop_child();
}
