// Controller binding tests with fake adapters; no network, device or desktop input.
#include "app/dictation_controller.h"
#include "common/executor.h"

#include <windows.h>

#include <cassert>
#include <functional>
#include <string>
#include <utility>
#include <vector>

using namespace lemonvox;
using namespace lemonvox::win;

namespace {

void pump_until(const bool &done) {
    const ULONGLONG deadline = GetTickCount64() + 5000;
    MSG message;
    while (!done && GetTickCount64() < deadline) {
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) DispatchMessageW(&message);
        if (!done) MsgWaitForMultipleObjects(0, nullptr, FALSE, 5, QS_ALLINPUT);
    }
}

struct FakeCapture final : CaptureAdapter {
    Executor &executor;
    std::vector<std::uint8_t> wav;
    AdapterError start_error = AdapterError::none;
    int stops = 0;
    int cancels = 0;
    explicit FakeCapture(Executor &e) : executor(e) {}
    void start(OperationId op, VoidCompletion done) override {
        executor.post([op, done, error = start_error] { done(op, {error}); });
    }
    void stop(OperationId op, BytesCompletion done) override {
        ++stops;
        executor.post([op, done, bytes = wav] { done(op, {AdapterError::none, bytes}); });
    }
    void cancel(OperationId) override { ++cancels; }
    void shutdown() override {}
};

// Serves the model inventory and fixed transcription/cleanup responses.
struct FakeTransport final : ByteTransport {
    Executor &executor;
    std::vector<std::string> paths;
    bool network_down = false;
    bool defer_models = false;
    std::function<void()> models_response;
    explicit FakeTransport(Executor &e) : executor(e) {}
    void send(OperationId op, TransportRequest request, TransportCompletion done) override {
        paths.push_back(request.url);
        const bool is_models = request.url.find("/models") != std::string::npos;
        TransportResponse response;
        if (network_down) {
            response.error = AdapterError::network;
        } else {
            response.status = 200;
            std::string body;
            if (is_models) {
                body = R"({"object":"list","data":[)"
                    R"({"id":"asr","object":"model","owned_by":"fixture","recipe":"whispercpp","downloaded":true,"labels":["transcription"]},)"
                    R"({"id":"llm","object":"model","owned_by":"fixture","recipe":"llamacpp","downloaded":true,"labels":["chat"]}]})";
            } else if (request.url.find("/audio/transcriptions") != std::string::npos) {
                body = R"({"text":"um hello world"})";
            } else {
                body = R"({"choices":[{"message":{"role":"assistant","content":"Hello world."},"finish_reason":"stop"}]})";
            }
            response.bytes.assign(body.begin(), body.end());
        }
        auto finish = [op, done, response] { done(op, response); };
        if (is_models && defer_models) {
            assert(!models_response);
            models_response = std::move(finish);
        } else {
            executor.post(std::move(finish));
        }
    }
    void respond_to_models() {
        assert(models_response);
        auto finish = std::move(models_response);
        models_response = {};
        executor.post(std::move(finish));
    }
    void cancel(OperationId) override {}
    void shutdown() override {}
};

struct FakeInsertion final : InsertionAdapter {
    Executor &executor;
    bool matches = true;
    AdapterError insert_error = AdapterError::none;
    int insert_calls = 0;
    std::string inserted;
    explicit FakeInsertion(Executor &e) : executor(e) {}
    void capture_original(OperationId op, TargetCompletion done) override {
        TargetResult result;
        result.target = {{7}, true, false, true, true};
        executor.post([op, done, result] { done(op, result); });
    }
    void inspect(OperationId op, TargetToken, TargetCompletion done) override {
        TargetResult result;
        result.target = {{7}, true, false, true, matches};
        executor.post([op, done, result] { done(op, result); });
    }
    void insert(OperationId op, TargetToken, std::string text, VoidCompletion done) override {
        ++insert_calls;
        if (insert_error == AdapterError::none) inserted = text;
        executor.post([op, done, error = insert_error] { done(op, {error}); });
    }
    void cancel(OperationId) override {}
    void shutdown() override {}
};

WinPreferences configured() {
    WinPreferences preferences;
    preferences.asr_model = "asr";
    preferences.cleanup_model = "llm";
    return preferences;
}

struct Harness {
    UiThreadExecutor executor;
    FakeCapture capture{executor};
    FakeTransport transport{executor};
    FakeInsertion insertion{executor};
    SnapshotPreferences preferences{configured()};
    std::vector<WorkflowPhase> phases;
    UserMessage failure;
    bool failed = false;
    bool inserted = false;
    std::wstring fallback;
    CaptureProblem problem = CaptureProblem::none;
    DictationController controller{capture, transport, insertion, preferences, events(),
        [this] { return problem; }};

    Harness() { capture.wav = std::vector<std::uint8_t>(64, 1); }

    ControllerEvents events() {
        ControllerEvents result;
        result.phase = [this](WorkflowPhase phase) { phases.push_back(phase); };
        result.failed = [this](const UserMessage &message) { failure = message; failed = true; };
        result.inserted = [this] { inserted = true; };
        result.copy_fallback = [this](const std::wstring &reason) { fallback = reason; };
        return result;
    }

    void wait_for_phase(WorkflowPhase phase) {
        bool reached = false;
        const ULONGLONG deadline = GetTickCount64() + 5000;
        MSG message;
        while (!reached && GetTickCount64() < deadline) {
            while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) DispatchMessageW(&message);
            reached = controller.phase() == phase;
            if (!reached) Sleep(2);
        }
        assert(reached);
    }
};

void full_dictation_inserts_once() {
    Harness h;
    assert(!h.controller.has_last_transcription());
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    h.controller.toggle();
    // Repeated finish actions during processing must not process twice.
    h.controller.toggle();
    assert(!h.controller.stop());
    pump_until(h.inserted);
    assert(h.inserted && !h.failed);
    assert(h.insertion.inserted == "Hello world.");
    assert(h.phases.front() == WorkflowPhase::preparing && h.phases.back() == WorkflowPhase::idle);
    assert(!h.controller.has_pending_text());
    assert(h.controller.has_last_transcription());
    std::string recovered;
    assert(!h.controller.copy_last_transcription([](const std::string &) { return false; }));
    for (int i = 0; i < 2; ++i) {
        assert(h.controller.copy_last_transcription([&](const std::string &text) { recovered = text; return true; }));
        assert(recovered == "Hello world.");
    }
    h.controller.cancel();
    assert(h.controller.has_last_transcription());
    assert(h.capture.stops == 1 && h.insertion.insert_calls == 1);
    h.controller.shutdown();
    assert(!h.controller.has_last_transcription());
}

void recording_deadline_finishes_once() {
    Harness h;
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    assert(h.controller.recording_tick(539999) == 0);
    assert(h.controller.recording_tick(541000) > 0.99);
    assert(h.controller.recording_tick(542000) == 0);
    h.controller.recording_tick(599999);
    assert(h.capture.stops == 0);
    h.controller.recording_tick(600000);
    h.controller.recording_tick(600050);
    assert(!h.controller.stop());
    pump_until(h.inserted);
    assert(h.capture.stops == 1 && h.insertion.insert_calls == 1);
    assert(h.insertion.inserted == "Hello world.");
}

void stop_button_finishes_once() {
    Harness h;
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    assert(h.controller.stop());
    assert(!h.controller.stop());
    pump_until(h.inserted);
    assert(h.inserted && h.capture.stops == 1 && h.insertion.insert_calls == 1);
}

void failed_dispatch_offers_copy() {
    Harness h;
    h.insertion.insert_error = AdapterError::insertion_unavailable;
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    h.controller.toggle();
    const ULONGLONG deadline = GetTickCount64() + 5000;
    MSG message;
    while (h.fallback.empty() && GetTickCount64() < deadline) {
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) DispatchMessageW(&message);
        Sleep(2);
    }
    assert(!h.fallback.empty() && h.insertion.inserted.empty());
    assert(h.controller.has_pending_text());
    assert(h.fallback.find(L"Paste unavailable") == 0);
    assert(h.fallback.find(L"field") == std::wstring::npos);
    std::string copied;
    assert(h.controller.copy_pending([&](const std::string &text) { copied = text; return true; }));
    assert(copied == "Hello world." && !h.controller.has_pending_text());
}

void invalid_configuration_fails_synchronously_with_settings_action() {
    Harness h;
    WinPreferences broken = configured();
    broken.endpoint = "ftp://example.com/v1";
    h.preferences.replace(broken);
    h.controller.toggle();
    assert(h.failed && h.failure.action == FailureAction::open_settings);
    assert(h.controller.phase() == WorkflowPhase::idle && !h.controller.busy());
    assert(h.transport.paths.empty());
}

void unavailable_server_stops_recording_without_a_stop_trigger() {
    Harness h;
    h.transport.network_down = true;
    h.transport.defer_models = true;
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    assert(!h.failed && h.transport.paths.size() == 1);
    h.transport.respond_to_models();
    pump_until(h.failed);
    assert(h.failed && h.failure.text.find(L"Server unavailable") == 0);
    assert(h.controller.phase() == WorkflowPhase::idle);
    assert(h.capture.stops == 0 && h.capture.cancels == 1 && h.transport.paths.size() == 1);
}

void quick_stop_waits_for_the_recordings_model_check() {
    Harness h;
    h.transport.defer_models = true;
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    assert(h.controller.stop());
    h.wait_for_phase(WorkflowPhase::transcribing);
    assert(h.transport.paths.size() == 1 && h.capture.stops == 1 && !h.failed);
    h.transport.respond_to_models();
    pump_until(h.inserted);
    assert(h.inserted && !h.failed && h.transport.paths.size() == 3);
}

void request_timeout_does_not_claim_server_is_unavailable() {
    WorkflowFailure failure;
    failure.source = WorkflowFailureSource::adapter;
    failure.adapter_error = AdapterError::timeout;
    const auto message = describe_failure(failure, CaptureProblem::none);
    assert(message.text.find(L"Server request timed out") == 0);
    assert(message.text.find(L"unavailable") == std::wstring::npos);
    assert(message.action == FailureAction::open_settings);
}

void microphone_denial_maps_to_privacy_action() {
    Harness h;
    h.capture.start_error = AdapterError::unavailable;
    h.problem = CaptureProblem::permission_denied;
    h.controller.toggle();
    pump_until(h.failed);
    assert(h.failed && h.failure.action == FailureAction::open_microphone_privacy);
}

void changed_original_does_not_block_completion_focus() {
    Harness h;
    h.insertion.matches = false;
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    h.controller.toggle();
    pump_until(h.inserted);
    assert(h.inserted && !h.failed && h.fallback.empty());
    assert(h.insertion.inserted == "Hello world." && h.insertion.insert_calls == 1);
}

void cancel_discards_late_results() {
    Harness h;
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    h.controller.toggle();
    h.controller.cancel();
    const ULONGLONG deadline = GetTickCount64() + 300;
    MSG message;
    while (GetTickCount64() < deadline) {
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) DispatchMessageW(&message);
        Sleep(2);
    }
    assert(!h.inserted && h.insertion.inserted.empty() && !h.failed);
    assert(h.controller.phase() == WorkflowPhase::idle);
    // A new operation can start after cancellation.
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    h.controller.cancel();
}

void diagnostics_stay_content_free() {
    Harness h;
    h.controller.toggle();
    h.wait_for_phase(WorkflowPhase::recording);
    h.controller.toggle();
    pump_until(h.inserted);
    const std::wstring log = h.controller.diagnostics().format();
    assert(log.find(L"insertion_succeeded") != std::wstring::npos);
    assert(log.find(L"cleanup total_ms=") != std::wstring::npos);
    assert(log.find(L"residency=unknown fidelity=unverified") != std::wstring::npos);
    assert(log.find(L"completion_tokens=unknown") != std::wstring::npos);
    assert(log.find(L"Hello") == std::wstring::npos && log.find(L"127.0.0.1") == std::wstring::npos);
}

void boundary_is_unique_and_prefixed() {
    const std::string a = make_multipart_boundary();
    const std::string b = make_multipart_boundary();
    assert(a.rfind("LemonVox-", 0) == 0 && a.size() == 45 && a != b);
}

} // namespace

int main() {
    full_dictation_inserts_once();
    recording_deadline_finishes_once();
    stop_button_finishes_once();
    failed_dispatch_offers_copy();
    invalid_configuration_fails_synchronously_with_settings_action();
    unavailable_server_stops_recording_without_a_stop_trigger();
    quick_stop_waits_for_the_recordings_model_check();
    request_timeout_does_not_claim_server_is_unavailable();
    microphone_denial_maps_to_privacy_action();
    changed_original_does_not_block_completion_focus();
    cancel_discards_late_results();
    diagnostics_stay_content_free();
    boundary_is_unique_and_prefixed();
    return 0;
}
