#include "recorder_native_bridge.h"

#if defined(_WIN32)
#include <audiopolicy.h>
#include "capture_session.h"
#include "mixed_capture_session.h"
#include "mp4_decode_validator.h"
#include "teams_mute_button_state.h"
#include "wasapi_capture.h"

#include <propkey.h>
#include <functiondiscoverykeys_devpkey.h>
#include <mfapi.h>
#include <mmdeviceapi.h>
#include <propvarutil.h>
#include <windows.h>
#include <oleauto.h>
#include <uiautomation.h>
#include <wrl/client.h>
#endif

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <cwchar>
#include <cwctype>
#include <iterator>
#include <limits>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace {

#if defined(_WIN32)
bool MatchesMuteTarget(HWND window, uint32_t pid, uint64_t created) noexcept {
    DWORD owner = 0;
    if (!GetWindowThreadProcessId(window, &owner) || owner != pid ||
        !IsWindowVisible(window) || GetAncestor(window, GA_ROOT) != window) return false;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, owner);
    if (!process) return false;
    FILETIME start{}, exit_time{}, kernel{}, user{};
    const BOOL ok = GetProcessTimes(process, &start, &exit_time, &kernel, &user);
    CloseHandle(process);
    return ok && ((static_cast<uint64_t>(start.dwHighDateTime) << 32) | start.dwLowDateTime) == created;
}

RecorderNativeTeamsMuteButtonState InspectTeamsMuteButton(HWND window,
    uint32_t request_pid = 0, uint64_t request_created = 0) noexcept {
    class ScopedComApartment final {
    public:
        ScopedComApartment() noexcept : result_(CoInitializeEx(nullptr, COINIT_MULTITHREADED)) {}
        ~ScopedComApartment() { if (result_ == S_OK || result_ == S_FALSE) CoUninitialize(); }
        HRESULT result() const noexcept { return result_; }
    private:
        HRESULT result_;
    } apartment;
    if (FAILED(apartment.result()) && apartment.result() != RPC_E_CHANGED_MODE) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    Microsoft::WRL::ComPtr<IUIAutomation> automation;
    HRESULT hr = CoCreateInstance(
        CLSID_CUIAutomation8,
        nullptr,
        CLSCTX_INPROC_SERVER,
        IID_PPV_ARGS(&automation));
    if (FAILED(hr)) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    Microsoft::WRL::ComPtr<IUIAutomationElement> root;
    hr = automation->ElementFromHandle(window, &root);
    if (FAILED(hr) || !root) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    VARIANT value;
    VariantInit(&value);
    value.vt = VT_BSTR;
    value.bstrVal = SysAllocString(L"microphone-button");
    if (value.bstrVal == nullptr) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    Microsoft::WRL::ComPtr<IUIAutomationCondition> condition;
    hr = automation->CreatePropertyCondition(UIA_AutomationIdPropertyId, value, &condition);
    VariantClear(&value);
    if (FAILED(hr) || !condition) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    Microsoft::WRL::ComPtr<IUIAutomationElementArray> matches;
    hr = root->FindAll(TreeScope_Subtree, condition.Get(), &matches);
    if (FAILED(hr) || !matches) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    int count = 0;
    hr = matches->get_Length(&count);
    if (FAILED(hr) || count < 0) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }
    if (count == 0) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_NOT_FOUND;
    }
    if (count != 1) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    Microsoft::WRL::ComPtr<IUIAutomationElement> button;
    hr = matches->GetElement(0, &button);
    if (FAILED(hr) || !button) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    CONTROLTYPEID control_type = 0;
    BOOL enabled = FALSE;
    BOOL offscreen = TRUE;
    if (FAILED(button->get_CurrentControlType(&control_type)) ||
        FAILED(button->get_CurrentIsEnabled(&enabled)) ||
        FAILED(button->get_CurrentIsOffscreen(&offscreen)) ||
        control_type != UIA_ButtonControlTypeId || enabled == FALSE || offscreen != FALSE) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    BSTR automation_id = nullptr;
    hr = button->get_CurrentAutomationId(&automation_id);
    const bool exact_id = SUCCEEDED(hr) && automation_id != nullptr &&
        std::wcscmp(automation_id, L"microphone-button") == 0;
    SysFreeString(automation_id);
    if (!exact_id) {
        return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }

    BSTR action_name = nullptr;
    hr = button->get_CurrentName(&action_name);
    const RecorderNativeTeamsMuteButtonState state = SUCCEEDED(hr) && action_name != nullptr
        ? recorder::teams::InterpretMicrophoneButtonAction(action_name)
        : RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    SysFreeString(action_name);
    if (request_pid != 0 && state == RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNMUTED) {
        Microsoft::WRL::ComPtr<IUIAutomationInvokePattern> invoke;
        if (FAILED(button->GetCurrentPatternAs(UIA_InvokePatternId, IID_PPV_ARGS(&invoke))) ||
            !invoke || !MatchesMuteTarget(window, request_pid, request_created))
            return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
        // Re-read the exact element immediately before the single request.
        BSTR current = nullptr;
        hr = button->get_CurrentName(&current);
        const bool can_mute = SUCCEEDED(hr) && current &&
            recorder::teams::InterpretMicrophoneButtonAction(current) == RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNMUTED;
        SysFreeString(current);
        if (!can_mute || FAILED(invoke->Invoke()))
            return RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    }
    return state;
}

class MediaFoundationRuntime final {
public:
    MediaFoundationRuntime() = default;

    HRESULT Start() noexcept {
        const HRESULT hr = MFStartup(MF_VERSION, MFSTARTUP_FULL);
        if (SUCCEEDED(hr)) {
            started_ = true;
        }
        return hr;
    }

    void Shutdown() noexcept {
        if (started_) {
            // All capture sessions and their sink writers are explicitly
            // destroyed before this call (see recorder_native_destroy).
            MFShutdown();
            started_ = false;
        }
    }

    ~MediaFoundationRuntime() { Shutdown(); }

    MediaFoundationRuntime(const MediaFoundationRuntime&) = delete;
    MediaFoundationRuntime& operator=(const MediaFoundationRuntime&) = delete;

private:
    bool started_ = false;
};
#endif

}  // namespace

struct RecorderNativeBridge {
    mutable std::mutex mutex;
    RecorderNativeState state = RECORDER_NATIVE_STATE_READY;
    RecorderNativeStats last_stats{};
    mutable std::string last_error;
    RecorderNativeMicrophonePcmCallback microphone_pcm_callback = nullptr;
    void* microphone_pcm_context = nullptr;
#if defined(_WIN32)
    bool split_tracks = false;
    MediaFoundationRuntime media_foundation;
    std::unique_ptr<recorder::bridge::CaptureSession> session;
    std::unique_ptr<recorder::bridge::MixedCaptureSession> mixed_session;
#endif
};

#if defined(_WIN32)
struct RecorderNativeEndpointEntry {
    std::uint32_t flow = RECORDER_NATIVE_ENDPOINT_FLOW_RENDER;
    std::uint32_t default_flags = 0;
    std::string endpoint_id;
    std::string friendly_name;
};

template <typename T>
class ComPtr final {
public:
    ~ComPtr() { Reset(); }
    T* Get() const { return value_; }
    T** Put() { Reset(); return &value_; }
    T* operator->() const { return value_; }
    void Reset() { if (value_ != nullptr) { value_->Release(); value_ = nullptr; } }
private:
    T* value_ = nullptr;
};

class ScopedCoInitialize final {
public:
    ScopedCoInitialize() : result_(CoInitializeEx(nullptr, COINIT_MULTITHREADED)) {}
    ~ScopedCoInitialize() { if (SUCCEEDED(result_)) { CoUninitialize(); } }
    HRESULT result() const { return result_; }
private:
    HRESULT result_;
};

HRESULT GetFriendlyEndpointName(IMMDevice* device, std::wstring* name) {
    if (device == nullptr || name == nullptr) { return E_POINTER; }
    ComPtr<IPropertyStore> properties;
    HRESULT result = device->OpenPropertyStore(STGM_READ, properties.Put());
    if (FAILED(result)) { return result; }
    PROPVARIANT value;
    PropVariantInit(&value);
    result = properties->GetValue(PKEY_Device_FriendlyName, &value);
    if (SUCCEEDED(result)) {
        *name = value.vt == VT_LPWSTR && value.pwszVal != nullptr
            ? value.pwszVal : L"(unnamed endpoint)";
    }
    PropVariantClear(&value);
    return result;
}

bool IsTeamsProcessId(DWORD process_id) {
    if (process_id == 0) { return false; }
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, process_id);
    if (process == nullptr) { return false; }
    wchar_t image_path[32'768]{};
    DWORD length = static_cast<DWORD>(std::size(image_path));
    const BOOL queried = QueryFullProcessImageNameW(process, 0, image_path, &length);
    CloseHandle(process);
    if (queried == FALSE || length == 0) { return false; }

    std::wstring executable(image_path, length);
    const std::size_t separator = executable.find_last_of(L"\\/");
    executable = separator == std::wstring::npos ? executable : executable.substr(separator + 1U);
    std::transform(executable.begin(), executable.end(), executable.begin(),
                   [](wchar_t value) { return static_cast<wchar_t>(std::towlower(value)); });
    return executable == L"teams.exe" || executable == L"ms-teams.exe";
}

bool EndpointHasActiveTeamsSession(IMMDevice* device) {
    ComPtr<IAudioSessionManager2> manager;
    if (FAILED(device->Activate(__uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr,
                                reinterpret_cast<void**>(manager.Put())))) {
        return false;
    }
    ComPtr<IAudioSessionEnumerator> sessions;
    if (FAILED(manager->GetSessionEnumerator(sessions.Put()))) { return false; }
    int count = 0;
    if (FAILED(sessions->GetCount(&count))) { return false; }
    for (int index = 0; index < count; ++index) {
        ComPtr<IAudioSessionControl> control;
        if (FAILED(sessions->GetSession(index, control.Put()))) { continue; }
        AudioSessionState state = AudioSessionStateInactive;
        if (FAILED(control->GetState(&state)) || state != AudioSessionStateActive) { continue; }
        ComPtr<IAudioSessionControl2> control2;
        if (FAILED(control->QueryInterface(__uuidof(IAudioSessionControl2),
                                           reinterpret_cast<void**>(control2.Put())))) {
            continue;
        }
        DWORD process_id = 0;
        if (SUCCEEDED(control2->GetProcessId(&process_id)) && IsTeamsProcessId(process_id)) {
            return true;
        }
    }
    return false;
}
#endif

struct RecorderNativeEndpointList {
#if defined(_WIN32)
    std::vector<RecorderNativeEndpointEntry> entries;
#endif
};

namespace {

constexpr char kVersion[] = "0.11.0";
constexpr char kInvalidHandleError[] = "RecorderNativeBridge handle is null.";

RecorderNativeStats EmptyStats(RecorderNativeCaptureMode mode) {
    RecorderNativeStats stats{};
    stats.struct_size = sizeof(stats);
    stats.mode = mode;
    stats.output_sample_rate = 48'000;
    stats.output_channels = 2;
    return stats;
}

void SetErrorLocked(RecorderNativeBridge* bridge, std::string message) {
    bridge->last_error = std::move(message);
}

bool IsValidMode(RecorderNativeCaptureMode mode) {
    return mode == RECORDER_NATIVE_CAPTURE_SYSTEM_LOOPBACK ||
        mode == RECORDER_NATIVE_CAPTURE_MICROPHONE ||
        mode == RECORDER_NATIVE_CAPTURE_PROCESS_LOOPBACK ||
        mode == RECORDER_NATIVE_CAPTURE_MIXED;
}

bool IsValidSelectedAudioSource(RecorderNativeSelectedAudioSource source) {
    return source == RECORDER_NATIVE_SELECTED_AUDIO_SYSTEM_LOOPBACK ||
        source == RECORDER_NATIVE_SELECTED_AUDIO_PROCESS_TREE_LOOPBACK;
}

bool IsNullOrEmpty(const char* value) {
    return value == nullptr || value[0] == '\0';
}

bool HasNoWindowTarget(const RecorderNativeSelectedWindowAvStartOptions& options) {
    return options.target_window_handle == 0 &&
        options.target_window_process_id == 0 &&
        options.target_window_process_creation_time_100ns == 0;
}

bool HasCompleteWindowTarget(const RecorderNativeSelectedWindowAvStartOptions& options) {
    return options.target_window_handle != 0 &&
        options.target_window_process_id != 0 &&
        options.target_window_process_creation_time_100ns != 0;
}

RecorderNativeResult Reject(
    RecorderNativeBridge* bridge,
    RecorderNativeResult result,
    const char* message) {
    if (bridge != nullptr) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        SetErrorLocked(bridge, message);
    }
    return result;
}

#if defined(_WIN32)
bool Utf8ToWide(const char* value, std::wstring* result) {
    if (value == nullptr || result == nullptr) {
        return false;
    }

    const std::size_t length = std::strlen(value);
    if (length > static_cast<std::size_t>(std::numeric_limits<int>::max())) {
        return false;
    }
    if (length == 0) {
        result->clear();
        return true;
    }

    const int required = MultiByteToWideChar(
        CP_UTF8,
        MB_ERR_INVALID_CHARS,
        value,
        static_cast<int>(length),
        nullptr,
        0);
    if (required <= 0) {
        return false;
    }

    result->assign(static_cast<std::size_t>(required), L'\0');
    return MultiByteToWideChar(
               CP_UTF8,
               MB_ERR_INVALID_CHARS,
               value,
               static_cast<int>(length),
               result->data(),
               required) == required;
}

bool WideToUtf8(const std::wstring& value, std::string* result) {
    if (result == nullptr) {
        return false;
    }
    if (value.empty()) {
        result->clear();
        return true;
    }
    if (value.size() > static_cast<std::size_t>(std::numeric_limits<int>::max())) {
        return false;
    }

    const int required = WideCharToMultiByte(
        CP_UTF8,
        WC_ERR_INVALID_CHARS,
        value.data(),
        static_cast<int>(value.size()),
        nullptr,
        0,
        nullptr,
        nullptr);
    if (required <= 0) {
        return false;
    }

    result->assign(static_cast<std::size_t>(required), '\0');
    return WideCharToMultiByte(
               CP_UTF8,
               WC_ERR_INVALID_CHARS,
               value.data(),
               static_cast<int>(value.size()),
               result->data(),
               required,
               nullptr,
               nullptr) == required;
}

bool EndsWithInsensitive(const std::wstring& value, std::wstring_view suffix) {
    return value.size() >= suffix.size() &&
        _wcsicmp(value.c_str() + value.size() - suffix.size(),
                  std::wstring(suffix).c_str()) == 0;
}

bool IsLegacyM4aPath(const std::wstring& path) {
    return EndsWithInsensitive(path, L".m4a");
}

bool IsAudioSafetyWorkPath(const std::wstring& path) {
    return EndsWithInsensitive(path, L".mp4");
}

#endif

}  // namespace

extern "C" RecorderNativeBridge* recorder_native_create(void) {
    try {
        auto bridge = std::make_unique<RecorderNativeBridge>();
#if defined(_WIN32)
        if (FAILED(bridge->media_foundation.Start())) {
            return nullptr;
        }
#endif
        bridge->last_stats =
            EmptyStats(RECORDER_NATIVE_CAPTURE_SYSTEM_LOOPBACK);
        return bridge.release();
    } catch (const std::bad_alloc&) {
        return nullptr;
    }
}

extern "C" void recorder_native_destroy(RecorderNativeBridge* bridge) {
    if (bridge == nullptr) {
        return;
    }

#if defined(_WIN32)
    bool should_stop = false;
    {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        should_stop = bridge->state == RECORDER_NATIVE_STATE_RECORDING;
    }
    if (should_stop) {
        (void)recorder_native_stop(bridge);
    }

    // A failed or interrupted start can leave a session allocated even when
    // the public state is no longer RECORDING.  Drop every session before
    // MFShutdown so writer/sink destruction cannot touch a shut-down runtime.
    {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->session.reset();
        bridge->mixed_session.reset();
    }
    bridge->media_foundation.Shutdown();
#endif

    delete bridge;
}

extern "C" RecorderNativeResult recorder_native_start_mixed(
    RecorderNativeBridge* bridge,
    const RecorderNativeMixedStartOptions* options) {
    if (bridge == nullptr) return RECORDER_NATIVE_INVALID_ARGUMENT;
    if (options == nullptr || options->struct_size < sizeof(RecorderNativeMixedStartOptions)) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT, "RecorderNativeMixedStartOptions has an invalid struct_size.");
    }
    if (options->output_path_utf8 == nullptr || options->output_path_utf8[0] == '\0' ||
        options->reserved != 0 || options->aac_bitrate_bps < 64000 || options->aac_bitrate_bps > 320000) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT, "Mixed capture requires an audio safety path, zero reserved field, and AAC bitrate from 64000 to 320000.");
    }
#if !defined(_WIN32)
    return Reject(bridge, RECORDER_NATIVE_NOT_IMPLEMENTED, "Native audio capture is implemented only on Windows.");
#else
    std::wstring output;
    std::wstring render;
    std::wstring microphone;
    if (!Utf8ToWide(options->output_path_utf8, &output) ||
        (options->render_endpoint_id_utf8 != nullptr && !Utf8ToWide(options->render_endpoint_id_utf8, &render)) ||
        (options->microphone_endpoint_id_utf8 != nullptr && !Utf8ToWide(options->microphone_endpoint_id_utf8, &microphone))) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT, "A mixed-capture path or endpoint ID is not valid UTF-8.");
    }
    if (!IsLegacyM4aPath(output) && !IsAudioSafetyWorkPath(output)) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT,
                      "Mixed capture requires an .mp4 safety work path (legacy .m4a is still accepted).");
    }
    recorder::bridge::MixedCaptureSessionConfig config;
    config.output_path = output;
    config.audio_output_is_work_file = IsAudioSafetyWorkPath(output);
    config.render_endpoint_id = std::move(render);
    config.microphone_endpoint_id = std::move(microphone);
    config.aac_bitrate_bps = options->aac_bitrate_bps;
    RecorderNativeState previous = RECORDER_NATIVE_STATE_READY;
    {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        if (bridge->state != RECORDER_NATIVE_STATE_READY && bridge->state != RECORDER_NATIVE_STATE_STOPPED) {
            SetErrorLocked(bridge, "Recorder cannot start from its current state.");
            return RECORDER_NATIVE_INVALID_STATE;
        }
        config.split_tracks = bridge->split_tracks;
        previous = bridge->state;
        bridge->state = RECORDER_NATIVE_STATE_STARTING;
        bridge->last_error.clear();
        bridge->last_stats = EmptyStats(RECORDER_NATIVE_CAPTURE_MIXED);
    }
    try {
        auto session = std::make_unique<recorder::bridge::MixedCaptureSession>();
        (void)session->SetMicrophonePcmCallback(
            bridge->microphone_pcm_callback,
            bridge->microphone_pcm_context);
        const RecorderNativeResult result = session->Start(std::move(config));
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->last_stats = session->stats();
        if (result != RECORDER_NATIVE_OK) {
            bridge->state = previous;
            SetErrorLocked(bridge, session->last_error());
            return result;
        }
        bridge->mixed_session = std::move(session);
        bridge->state = RECORDER_NATIVE_STATE_RECORDING;
        return RECORDER_NATIVE_OK;
    } catch (const std::bad_alloc&) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->state = previous;
        SetErrorLocked(bridge, "Allocating the mixed capture session failed.");
        return RECORDER_NATIVE_INTERNAL_ERROR;
    } catch (...) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->state = previous;
        SetErrorLocked(bridge, "Starting mixed capture failed unexpectedly.");
        return RECORDER_NATIVE_INTERNAL_ERROR;
    }
#endif
}

extern "C" RecorderNativeResult recorder_native_start_selected_audio(
    RecorderNativeBridge* bridge,
    const RecorderNativeSelectedAudioStartOptions* options) {
    if (bridge == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    if (options == nullptr ||
        options->struct_size < sizeof(RecorderNativeSelectedAudioStartOptions)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "RecorderNativeSelectedAudioStartOptions has an invalid struct_size.");
    }
    if (!IsValidSelectedAudioSource(options->audio_source)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "The selected-audio source is invalid.");
    }
    if (IsNullOrEmpty(options->output_path_utf8) || options->reserved != 0 ||
        options->aac_bitrate_bps < 64'000 || options->aac_bitrate_bps > 320'000) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "Selected-audio capture requires a path, zero reserved field, and AAC bitrate from 64000 to 320000.");
    }
    if (options->audio_source == RECORDER_NATIVE_SELECTED_AUDIO_SYSTEM_LOOPBACK) {
        if (options->target_process_id != 0 || options->included_process_tree != 0 ||
            options->expected_process_creation_time_100ns != 0) {
            return Reject(
                bridge,
                RECORDER_NATIVE_INVALID_ARGUMENT,
                "System loopback requires process identity fields to be zero.");
        }
    } else if (options->target_process_id == 0 ||
               options->included_process_tree != 1 ||
               options->expected_process_creation_time_100ns == 0 ||
               !IsNullOrEmpty(options->render_endpoint_id_utf8)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "Process-tree loopback requires a root PID, creation time, included_process_tree=1, and no render endpoint.");
    }

#if !defined(_WIN32)
    return Reject(
        bridge,
        RECORDER_NATIVE_NOT_IMPLEMENTED,
        "Native selected-audio capture is implemented only on Windows.");
#else
    std::wstring output;
    std::wstring render;
    std::wstring microphone;
    if (!Utf8ToWide(options->output_path_utf8, &output) ||
        (!IsNullOrEmpty(options->render_endpoint_id_utf8) &&
         !Utf8ToWide(options->render_endpoint_id_utf8, &render)) ||
        (!IsNullOrEmpty(options->microphone_endpoint_id_utf8) &&
         !Utf8ToWide(options->microphone_endpoint_id_utf8, &microphone))) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "A selected-audio path or endpoint ID is not valid UTF-8.");
    }
    if (!IsLegacyM4aPath(output) && !IsAudioSafetyWorkPath(output)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "Selected-audio capture requires an .mp4 safety work path (legacy .m4a is still accepted).");
    }

    recorder::bridge::MixedCaptureSessionConfig config;
    config.mode = RECORDER_NATIVE_CAPTURE_SELECTED_APP_MIXED;
    config.output_path = std::move(output);
    config.audio_output_is_work_file =
        IsAudioSafetyWorkPath(config.output_path.wstring());
    config.render_endpoint_id = std::move(render);
    config.microphone_endpoint_id = std::move(microphone);
    config.target_process_id = options->target_process_id;
    config.expected_process_creation_time_100ns = options->expected_process_creation_time_100ns;
    config.aac_bitrate_bps = options->aac_bitrate_bps;

    RecorderNativeState previous = RECORDER_NATIVE_STATE_READY;
    {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        if (bridge->state != RECORDER_NATIVE_STATE_READY &&
            bridge->state != RECORDER_NATIVE_STATE_STOPPED) {
            SetErrorLocked(bridge, "Recorder cannot start from its current state.");
            return RECORDER_NATIVE_INVALID_STATE;
        }
        config.split_tracks = bridge->split_tracks;
        previous = bridge->state;
        bridge->state = RECORDER_NATIVE_STATE_STARTING;
        bridge->last_error.clear();
        bridge->last_stats = EmptyStats(RECORDER_NATIVE_CAPTURE_SELECTED_APP_MIXED);
    }
    try {
        auto session = std::make_unique<recorder::bridge::MixedCaptureSession>();
        (void)session->SetMicrophonePcmCallback(
            bridge->microphone_pcm_callback,
            bridge->microphone_pcm_context);
        const RecorderNativeResult result = session->Start(std::move(config));
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->last_stats = session->stats();
        if (result != RECORDER_NATIVE_OK) {
            bridge->state = previous;
            SetErrorLocked(bridge, session->last_error());
            return result;
        }
        bridge->mixed_session = std::move(session);
        bridge->state = RECORDER_NATIVE_STATE_RECORDING;
        return RECORDER_NATIVE_OK;
    } catch (const std::bad_alloc&) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->state = previous;
        SetErrorLocked(bridge, "Allocating the selected-audio capture session failed.");
        return RECORDER_NATIVE_INTERNAL_ERROR;
    } catch (...) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->state = previous;
        SetErrorLocked(bridge, "Starting selected-audio capture failed unexpectedly.");
        return RECORDER_NATIVE_INTERNAL_ERROR;
    }
#endif
}

extern "C" RecorderNativeResult recorder_native_start_selected_window_av(
    RecorderNativeBridge* bridge,
    const RecorderNativeSelectedWindowAvStartOptions* options) {
    if (bridge == nullptr) return RECORDER_NATIVE_INVALID_ARGUMENT;
    if (options == nullptr ||
        options->struct_size < sizeof(RecorderNativeSelectedWindowAvStartOptions) ||
        !IsValidSelectedAudioSource(options->audio_source) ||
        IsNullOrEmpty(options->audio_output_path_utf8) ||
        IsNullOrEmpty(options->video_output_path_utf8) || options->reserved != 0 ||
        (!HasNoWindowTarget(*options) && !HasCompleteWindowTarget(*options)) ||
        options->video_width < 2 || options->video_width > 1920 ||
        options->video_height < 2 || options->video_height > 1080 ||
        (options->video_width % 2) != 0 || (options->video_height % 2) != 0 ||
        options->video_frame_rate == 0 || options->video_frame_rate > 60 ||
        options->video_bitrate_bps < 250'000 || options->video_bitrate_bps > 12'000'000 ||
        options->aac_bitrate_bps < 64'000 || options->aac_bitrate_bps > 320'000) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT,
                      "Selected-window A/V options are incomplete or outside the supported profile.");
    }
    if (options->audio_source == RECORDER_NATIVE_SELECTED_AUDIO_SYSTEM_LOOPBACK) {
        if (options->audio_target_process_id != 0 || options->included_process_tree != 0 ||
            options->audio_process_creation_time_100ns != 0) {
            return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT,
                          "System-loopback A/V cannot include an audio process identity.");
        }
    } else if (options->audio_target_process_id == 0 || options->included_process_tree != 1 ||
               options->audio_process_creation_time_100ns == 0 ||
               !IsNullOrEmpty(options->render_endpoint_id_utf8)) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT,
                      "Selected-process A/V requires an exact audio process tree and no render endpoint.");
    }
#if !defined(_WIN32)
    return Reject(bridge, RECORDER_NATIVE_NOT_IMPLEMENTED,
                  "Native selected-window capture is implemented only on Windows.");
#else
    std::wstring audio_output;
    std::wstring video_output;
    std::wstring render;
    std::wstring microphone;
    if (!Utf8ToWide(options->audio_output_path_utf8, &audio_output) ||
        !Utf8ToWide(options->video_output_path_utf8, &video_output) ||
        (!IsNullOrEmpty(options->render_endpoint_id_utf8) &&
         !Utf8ToWide(options->render_endpoint_id_utf8, &render)) ||
        (!IsNullOrEmpty(options->microphone_endpoint_id_utf8) &&
         !Utf8ToWide(options->microphone_endpoint_id_utf8, &microphone))) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT,
                      "A selected-window A/V path or endpoint ID is not valid UTF-8.");
    }
    if ((!IsLegacyM4aPath(audio_output) &&
         !IsAudioSafetyWorkPath(audio_output)) ||
        !EndsWithInsensitive(video_output, L".mp4")) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT,
                      "Selected-window A/V requires an audio safety work path and MP4 output path.");
    }
    recorder::bridge::MixedCaptureSessionConfig config;
    config.mode = RECORDER_NATIVE_CAPTURE_SELECTED_WINDOW_AV;
    config.output_path = std::move(audio_output);
    config.audio_output_is_work_file =
        IsAudioSafetyWorkPath(config.output_path.wstring());
    config.video_output_path = std::move(video_output);
    config.render_endpoint_id = std::move(render);
    config.microphone_endpoint_id = std::move(microphone);
    config.target_process_id = options->audio_target_process_id;
    config.expected_process_creation_time_100ns = options->audio_process_creation_time_100ns;
    config.target_window_handle = static_cast<std::uintptr_t>(options->target_window_handle);
    config.target_window_process_id = options->target_window_process_id;
    config.target_window_process_creation_time_100ns =
        options->target_window_process_creation_time_100ns;
    config.video_width = options->video_width;
    config.video_height = options->video_height;
    config.video_frame_rate = options->video_frame_rate;
    config.video_bitrate_bps = options->video_bitrate_bps;
    config.aac_bitrate_bps = options->aac_bitrate_bps;

    RecorderNativeState previous = RECORDER_NATIVE_STATE_READY;
    {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        if (bridge->state != RECORDER_NATIVE_STATE_READY &&
            bridge->state != RECORDER_NATIVE_STATE_STOPPED) {
            SetErrorLocked(bridge, "Recorder cannot start from its current state.");
            return RECORDER_NATIVE_INVALID_STATE;
        }
        config.split_tracks = bridge->split_tracks;
        previous = bridge->state;
        bridge->state = RECORDER_NATIVE_STATE_STARTING;
        bridge->last_error.clear();
        bridge->last_stats = EmptyStats(RECORDER_NATIVE_CAPTURE_SELECTED_WINDOW_AV);
    }
    try {
        auto session = std::make_unique<recorder::bridge::MixedCaptureSession>();
        (void)session->SetMicrophonePcmCallback(
            bridge->microphone_pcm_callback,
            bridge->microphone_pcm_context);
        const RecorderNativeResult result = session->Start(std::move(config));
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->last_stats = session->stats();
        if (result != RECORDER_NATIVE_OK) {
            bridge->state = previous;
            SetErrorLocked(bridge, session->last_error());
            return result;
        }
        bridge->mixed_session = std::move(session);
        bridge->state = RECORDER_NATIVE_STATE_RECORDING;
        return RECORDER_NATIVE_OK;
    } catch (const std::bad_alloc&) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->state = previous;
        SetErrorLocked(bridge, "Allocating the selected-window A/V session failed.");
        return RECORDER_NATIVE_INTERNAL_ERROR;
    } catch (...) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->state = previous;
        SetErrorLocked(bridge, "Starting selected-window A/V capture failed unexpectedly.");
        return RECORDER_NATIVE_INTERNAL_ERROR;
    }
#endif
}

extern "C" RecorderNativeResult recorder_native_set_video_target(
    RecorderNativeBridge* bridge,
    const RecorderNativeVideoTargetOptions* options) {
    if (bridge == nullptr) return RECORDER_NATIVE_INVALID_ARGUMENT;
    if (options == nullptr ||
        options->struct_size < sizeof(RecorderNativeVideoTargetOptions) ||
        options->reserved != 0 || options->reserved2 != 0 ||
        options->target_window_handle == 0 || options->target_window_process_id == 0 ||
        options->target_window_process_creation_time_100ns == 0) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT,
                      "Exact-window video target options are incomplete or malformed.");
    }
#if !defined(_WIN32)
    return Reject(bridge, RECORDER_NATIVE_NOT_IMPLEMENTED,
                  "Dynamic exact-window capture is implemented only on Windows.");
#else
    std::lock_guard<std::mutex> lock(bridge->mutex);
    if (bridge->state != RECORDER_NATIVE_STATE_RECORDING ||
        !bridge->mixed_session ||
        bridge->mixed_session->stats().mode != RECORDER_NATIVE_CAPTURE_SELECTED_WINDOW_AV) {
        SetErrorLocked(bridge,
                       "Exact-window video can change only while an A/V recording is active.");
        return RECORDER_NATIVE_INVALID_STATE;
    }
    const RecorderNativeResult result = bridge->mixed_session->SetVideoTarget(
        static_cast<std::uintptr_t>(options->target_window_handle),
        options->target_window_process_id,
        options->target_window_process_creation_time_100ns);
    bridge->last_stats = bridge->mixed_session->stats();
    if (result == RECORDER_NATIVE_OK) {
        bridge->last_error.clear();
    } else {
        SetErrorLocked(bridge, bridge->mixed_session->last_error());
    }
    return result;
#endif
}

extern "C" RecorderNativeResult recorder_native_disable_video_target(
    RecorderNativeBridge* bridge) {
    if (bridge == nullptr) return RECORDER_NATIVE_INVALID_ARGUMENT;
#if !defined(_WIN32)
    return Reject(bridge, RECORDER_NATIVE_NOT_IMPLEMENTED,
                  "Dynamic exact-window capture is implemented only on Windows.");
#else
    std::lock_guard<std::mutex> lock(bridge->mutex);
    if (bridge->state != RECORDER_NATIVE_STATE_RECORDING ||
        !bridge->mixed_session ||
        bridge->mixed_session->stats().mode != RECORDER_NATIVE_CAPTURE_SELECTED_WINDOW_AV) {
        SetErrorLocked(bridge,
                       "Exact-window video can change only while an A/V recording is active.");
        return RECORDER_NATIVE_INVALID_STATE;
    }
    const RecorderNativeResult result = bridge->mixed_session->DisableVideoTarget();
    bridge->last_stats = bridge->mixed_session->stats();
    if (result == RECORDER_NATIVE_OK) {
        bridge->last_error.clear();
    } else {
        SetErrorLocked(bridge, bridge->mixed_session->last_error());
    }
    return result;
#endif
}

extern "C" RecorderNativeResult recorder_native_validate_h264_aac_mp4(
    const char* path_utf8) {
    if (IsNullOrEmpty(path_utf8)) return RECORDER_NATIVE_INVALID_ARGUMENT;
#if !defined(_WIN32)
    return RECORDER_NATIVE_NOT_IMPLEMENTED;
#else
    std::wstring path;
    if (!Utf8ToWide(path_utf8, &path) || path.size() < 4 ||
        _wcsicmp(path.c_str() + path.size() - 4, L".mp4") != 0) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    recorder::mp4::validation::Report report{};
    return recorder::mp4::validation::ProbeDecodableH264AacMp4(path, &report, nullptr) ==
            recorder::mp4::validation::Error::Ok
        ? RECORDER_NATIVE_OK : RECORDER_NATIVE_IO_ERROR;
#endif
}

extern "C" RecorderNativeResult recorder_native_validate_aac_m4a(
    const char* path_utf8) {
    if (IsNullOrEmpty(path_utf8)) return RECORDER_NATIVE_INVALID_ARGUMENT;
#if !defined(_WIN32)
    (void)path_utf8;
    return RECORDER_NATIVE_NOT_IMPLEMENTED;
#else
    std::wstring path;
    if (!Utf8ToWide(path_utf8, &path) || path.size() < 4) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    const wchar_t* const extension = path.c_str() + path.size() - 4;
    // v0.9 audio safety files are fragmented MP4s named recording.mp4. The
    // historical ABI name is retained for compatibility, but both AAC-only
    // ISO-BMFF extensions must reach the decode-to-EOS publication gate.
    if (_wcsicmp(extension, L".m4a") != 0 &&
        _wcsicmp(extension, L".mp4") != 0) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    recorder::mp4::validation::Report report{};
    return recorder::mp4::validation::ProbeDecodableAacM4a(path, &report, nullptr) ==
            recorder::mp4::validation::Error::Ok
        ? RECORDER_NATIVE_OK : RECORDER_NATIVE_IO_ERROR;
#endif
}

extern "C" RecorderNativeResult recorder_native_set_split_tracks(
    RecorderNativeBridge* bridge, std::uint32_t enabled) {
    if (!bridge || enabled > 1) return RECORDER_NATIVE_INVALID_ARGUMENT;
#if defined(_WIN32)
    std::lock_guard<std::mutex> lock(bridge->mutex);
    bridge->split_tracks = enabled != 0;
    return RECORDER_NATIVE_OK;
#else
    return RECORDER_NATIVE_NOT_IMPLEMENTED;
#endif
}

extern "C" RecorderNativeResult recorder_native_set_recording_paused(
    RecorderNativeBridge* bridge, std::uint32_t paused) {
    if (!bridge || paused > 1) return RECORDER_NATIVE_INVALID_ARGUMENT;
#if defined(_WIN32)
    std::lock_guard<std::mutex> lock(bridge->mutex);
    if (bridge->state != RECORDER_NATIVE_STATE_RECORDING || !bridge->mixed_session)
        return RECORDER_NATIVE_INVALID_STATE;
    return bridge->mixed_session->SetRecordingPaused(paused != 0);
#else
    return RECORDER_NATIVE_NOT_IMPLEMENTED;
#endif
}

extern "C" RecorderNativeResult recorder_native_set_microphone_muted(
    RecorderNativeBridge* bridge,
    std::uint32_t muted) {
    if (bridge == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    if (muted > 1U) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "Microphone muted state must be 0 or 1.");
    }

#if !defined(_WIN32)
    return Reject(
        bridge,
        RECORDER_NATIVE_NOT_IMPLEMENTED,
        "Native audio capture is implemented only on Windows.");
#else
    std::lock_guard<std::mutex> lock(bridge->mutex);
    if (bridge->state != RECORDER_NATIVE_STATE_RECORDING ||
        !bridge->mixed_session) {
        SetErrorLocked(
            bridge,
            "Microphone mute is available only while mixed capture is recording.");
        return RECORDER_NATIVE_INVALID_STATE;
    }

    const RecorderNativeResult result =
        bridge->mixed_session->SetMicrophoneMuted(muted != 0U);
    if (result != RECORDER_NATIVE_OK) {
        SetErrorLocked(bridge, bridge->mixed_session->last_error());
    } else {
        bridge->last_error.clear();
    }
    return result;
#endif
}

extern "C" RecorderNativeResult recorder_native_set_microphone_pcm_callback(
    RecorderNativeBridge* bridge,
    RecorderNativeMicrophonePcmCallback callback,
    void* context) {
    if (bridge == nullptr || (callback == nullptr && context != nullptr)) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }

    std::lock_guard<std::mutex> lock(bridge->mutex);
    bridge->microphone_pcm_callback = callback;
    bridge->microphone_pcm_context = context;
#if defined(_WIN32)
    if (bridge->mixed_session) {
        return bridge->mixed_session->SetMicrophonePcmCallback(callback, context);
    }
#endif
    return RECORDER_NATIVE_OK;
}

extern "C" RecorderNativeResult recorder_native_start(
    RecorderNativeBridge* bridge) {
    if (bridge == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    return Reject(
        bridge,
        RECORDER_NATIVE_INVALID_ARGUMENT,
        "Start options and an output path are required.");
}

extern "C" RecorderNativeResult recorder_native_start_with_options(
    RecorderNativeBridge* bridge,
    const RecorderNativeStartOptions* options) {
    if (bridge == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    if (options == nullptr ||
        options->struct_size < sizeof(RecorderNativeStartOptions)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "RecorderNativeStartOptions has an invalid struct_size.");
    }
    if (!IsValidMode(options->mode)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "The requested capture mode is invalid.");
    }
    if (options->mode == RECORDER_NATIVE_CAPTURE_MIXED) {
        return Reject(bridge, RECORDER_NATIVE_INVALID_ARGUMENT,
            "Use recorder_native_start_mixed for mixed M4A capture.");
    }
    if (options->output_path_utf8 == nullptr ||
        options->output_path_utf8[0] == '\0') {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "A non-empty UTF-8 output path is required.");
    }
    if (options->reserved != 0) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "RecorderNativeStartOptions.reserved must be zero.");
    }
    if (options->mode == RECORDER_NATIVE_CAPTURE_PROCESS_LOOPBACK &&
        options->target_process_id == 0) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "Process-loopback capture requires a non-zero target PID.");
    }
    if (options->mode == RECORDER_NATIVE_CAPTURE_PROCESS_LOOPBACK &&
        options->endpoint_id_utf8 != nullptr && options->endpoint_id_utf8[0] != '\0') {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "Process-loopback capture does not accept an endpoint ID.");
    }
    if (options->mode != RECORDER_NATIVE_CAPTURE_PROCESS_LOOPBACK &&
        options->target_process_id != 0) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "Only process-loopback capture accepts a target PID.");
    }

#if !defined(_WIN32)
    return Reject(
        bridge,
        RECORDER_NATIVE_NOT_IMPLEMENTED,
        "Native audio capture is implemented only on Windows.");
#else
    recorder::bridge::CaptureSessionConfig config;
    config.mode = options->mode;
    std::wstring output_path;
    if (!Utf8ToWide(options->output_path_utf8, &output_path)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "The output path is not valid UTF-8.");
    }
    config.output_path = std::move(output_path);
    if (options->endpoint_id_utf8 != nullptr &&
        !Utf8ToWide(options->endpoint_id_utf8, &config.endpoint_id)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INVALID_ARGUMENT,
            "The endpoint ID is not valid UTF-8.");
    }
    config.target_process_id = options->target_process_id;

    RecorderNativeState previous_state = RECORDER_NATIVE_STATE_READY;
    {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        if (bridge->state != RECORDER_NATIVE_STATE_READY &&
            bridge->state != RECORDER_NATIVE_STATE_STOPPED) {
            SetErrorLocked(
                bridge,
                bridge->state == RECORDER_NATIVE_STATE_RECORDING
                    ? "Recorder is already recording."
                    : "Recorder cannot start from its current state.");
            return RECORDER_NATIVE_INVALID_STATE;
        }
        previous_state = bridge->state;
        bridge->state = RECORDER_NATIVE_STATE_STARTING;
        bridge->last_error.clear();
        bridge->last_stats = EmptyStats(options->mode);
    }

    try {
        auto session = std::make_unique<recorder::bridge::CaptureSession>();
        const RecorderNativeResult result = session->Start(std::move(config));
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->last_stats = session->stats();
        if (result != RECORDER_NATIVE_OK) {
            bridge->state = previous_state;
            SetErrorLocked(bridge, session->last_error());
            return result;
        }
        bridge->session = std::move(session);
        bridge->state = RECORDER_NATIVE_STATE_RECORDING;
        return RECORDER_NATIVE_OK;
    } catch (const std::bad_alloc&) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->state = previous_state;
        SetErrorLocked(bridge, "Allocating the native capture session failed.");
        return RECORDER_NATIVE_INTERNAL_ERROR;
    } catch (...) {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        bridge->state = previous_state;
        SetErrorLocked(
            bridge,
            "Starting the native capture session failed unexpectedly.");
        return RECORDER_NATIVE_INTERNAL_ERROR;
    }
#endif
}

extern "C" RecorderNativeResult recorder_native_read_teams_mute_button_state(
    uint64_t window_handle,
    uint32_t* out_state) {
    if (window_handle == 0 || out_state == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }

#if !defined(_WIN32)
    *out_state = RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
    return RECORDER_NATIVE_NOT_IMPLEMENTED;
#else
    const auto window = reinterpret_cast<HWND>(static_cast<uintptr_t>(window_handle));
    if (!IsWindow(window)) {
        *out_state = RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE;
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    *out_state = static_cast<uint32_t>(InspectTeamsMuteButton(window));
    return RECORDER_NATIVE_OK;
#endif
}

extern "C" RecorderNativeResult recorder_native_request_teams_mute(
    uint64_t window_handle, uint32_t pid, uint64_t creation_time) {
#if defined(_WIN32)
    auto window = reinterpret_cast<HWND>(static_cast<uintptr_t>(window_handle));
    if (!pid || !creation_time || !MatchesMuteTarget(window, pid, creation_time))
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    const auto state = InspectTeamsMuteButton(window, pid, creation_time);
    return state == RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNMUTED ||
           state == RECORDER_NATIVE_TEAMS_MUTE_BUTTON_MUTED
        ? RECORDER_NATIVE_OK : RECORDER_NATIVE_CAPTURE_ERROR;
#else
    return RECORDER_NATIVE_NOT_IMPLEMENTED;
#endif
}

extern "C" RecorderNativeResult recorder_native_stop(
    RecorderNativeBridge* bridge) {
    if (bridge == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }

#if !defined(_WIN32)
    std::lock_guard<std::mutex> lock(bridge->mutex);
    if (bridge->state == RECORDER_NATIVE_STATE_READY ||
        bridge->state == RECORDER_NATIVE_STATE_STOPPED) {
        bridge->last_error.clear();
        return RECORDER_NATIVE_OK;
    }
    SetErrorLocked(bridge, "Recorder cannot stop from its current state.");
    return RECORDER_NATIVE_INVALID_STATE;
#else
    recorder::bridge::CaptureSession* session = nullptr;
    {
        std::lock_guard<std::mutex> lock(bridge->mutex);
        if (bridge->state == RECORDER_NATIVE_STATE_READY ||
            bridge->state == RECORDER_NATIVE_STATE_STOPPED) {
            bridge->last_error.clear();
            return RECORDER_NATIVE_OK;
        }
        if (bridge->state != RECORDER_NATIVE_STATE_RECORDING ||
            (!bridge->session && !bridge->mixed_session)) {
            SetErrorLocked(
                bridge,
                "Recorder cannot stop from its current state.");
            return RECORDER_NATIVE_INVALID_STATE;
        }
        bridge->state = RECORDER_NATIVE_STATE_STOPPING;
        session = bridge->session.get();
    }
    RecorderNativeResult result = RECORDER_NATIVE_OK;
    RecorderNativeStats stats{};
    std::string error;
    if (session != nullptr) {
        result = session->Stop(); stats = session->stats(); error = session->last_error();
    } else {
        recorder::bridge::MixedCaptureSession* mixed = nullptr;
        { std::lock_guard<std::mutex> lock(bridge->mutex); mixed = bridge->mixed_session.get(); }
        result = mixed->Stop(); stats = mixed->stats(); error = mixed->last_error();
    }

    std::lock_guard<std::mutex> lock(bridge->mutex);
    bridge->last_stats = stats;
    bridge->session.reset();
    bridge->mixed_session.reset();
    // The failed session has been destroyed above. Keep its diagnostic but
    // return the bridge to a restartable terminal state; application recovery
    // owns the preserved media and decides when another start may occur.
    bridge->state = RECORDER_NATIVE_STATE_STOPPED;
    if (result == RECORDER_NATIVE_OK) {
        bridge->last_error.clear();
    } else {
        SetErrorLocked(bridge, error);
    }
    return result;
#endif
}

extern "C" RecorderNativeState recorder_native_get_state(
    const RecorderNativeBridge* bridge) {
    if (bridge == nullptr) {
        return RECORDER_NATIVE_STATE_FAULTED;
    }
    std::lock_guard<std::mutex> lock(bridge->mutex);
#if defined(_WIN32)
    if (bridge->state == RECORDER_NATIVE_STATE_RECORDING && (bridge->session || bridge->mixed_session)) {
        const RecorderNativeResult health = bridge->session ? bridge->session->health_result() : bridge->mixed_session->health_result();
        if (health != RECORDER_NATIVE_OK) {
            const std::string session_error = bridge->session ? bridge->session->last_error() : bridge->mixed_session->last_error();
            if (!session_error.empty()) {
                bridge->last_error = session_error;
            }
            return RECORDER_NATIVE_STATE_FAULTED;
        }
    }
#endif
    return bridge->state;
}

extern "C" RecorderNativeResult recorder_native_get_stats(
    const RecorderNativeBridge* bridge,
    RecorderNativeStats* stats) {
    if (bridge == nullptr || stats == nullptr ||
        stats->struct_size < RECORDER_NATIVE_STATS_V1_SIZE) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    const std::uint32_t caller_size = stats->struct_size;
    const auto copy_stats = [stats, caller_size](const RecorderNativeStats& source) {
        const std::size_t bytes = caller_size < sizeof(RecorderNativeStats)
            ? caller_size : sizeof(RecorderNativeStats);
        std::memcpy(stats, &source, bytes);
        // struct_size describes the caller-owned buffer, not the native
        // implementation's newest layout. This keeps v1 callers stable.
        stats->struct_size = caller_size;
    };

    std::lock_guard<std::mutex> lock(bridge->mutex);
#if defined(_WIN32)
    if (bridge->session) {
        copy_stats(bridge->session->stats());
        const RecorderNativeResult health = bridge->session->health_result();
        if (health != RECORDER_NATIVE_OK) {
            const std::string session_error = bridge->session->last_error();
            if (!session_error.empty()) {
                bridge->last_error = session_error;
            }
            return health;
        }
        return RECORDER_NATIVE_OK;
    }
    if (bridge->mixed_session) {
        copy_stats(bridge->mixed_session->stats());
        const RecorderNativeResult health = bridge->mixed_session->health_result();
        if (health != RECORDER_NATIVE_OK) {
            const std::string session_error = bridge->mixed_session->last_error();
            if (!session_error.empty()) bridge->last_error = session_error;
            return health;
        }
        return RECORDER_NATIVE_OK;
    }
#endif
    copy_stats(bridge->last_stats);
    return RECORDER_NATIVE_OK;
}

extern "C" RecorderNativeResult recorder_native_enumerate_endpoints(
    RecorderNativeBridge* bridge,
    RecorderNativeEndpointList** out_list) {
    if (out_list == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    *out_list = nullptr;
    if (bridge == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }

#if !defined(_WIN32)
    return Reject(
        bridge,
        RECORDER_NATIVE_NOT_IMPLEMENTED,
        "Endpoint enumeration is implemented only on Windows.");
#else
    std::vector<recorder::audio::EndpointInfo> endpoints;
    recorder::audio::CaptureError capture_error;
    const HRESULT enumeration_result =
        recorder::audio::WasapiCapture::EnumerateEndpoints(&endpoints, &capture_error);
    if (FAILED(enumeration_result)) {
        std::string error_text;
        if (!WideToUtf8(capture_error.message, &error_text) || error_text.empty()) {
            error_text = "Enumerating active audio endpoints failed.";
        }
        return Reject(bridge, RECORDER_NATIVE_CAPTURE_ERROR, error_text.c_str());
    }

    try {
        auto list = std::make_unique<RecorderNativeEndpointList>();
        list->entries.reserve(endpoints.size());
        for (const auto& endpoint : endpoints) {
            RecorderNativeEndpointEntry entry;
            entry.flow = endpoint.flow == recorder::audio::EndpointFlow::Render
                ? RECORDER_NATIVE_ENDPOINT_FLOW_RENDER
                : RECORDER_NATIVE_ENDPOINT_FLOW_CAPTURE;
            entry.default_flags = endpoint.default_flags;
            if (!WideToUtf8(endpoint.endpoint_id, &entry.endpoint_id) ||
                !WideToUtf8(endpoint.friendly_name, &entry.friendly_name)) {
                return Reject(
                    bridge,
                    RECORDER_NATIVE_INTERNAL_ERROR,
                    "Converting an audio endpoint name or ID to UTF-8 failed.");
            }
            list->entries.push_back(std::move(entry));
        }
        *out_list = list.release();
        return RECORDER_NATIVE_OK;
    } catch (const std::bad_alloc&) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INTERNAL_ERROR,
            "Allocating the audio endpoint snapshot failed.");
    } catch (...) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INTERNAL_ERROR,
            "Enumerating audio endpoints failed unexpectedly.");
    }
#endif
}

extern "C" RecorderNativeResult recorder_native_probe_teams_render_endpoints(
    RecorderNativeBridge* bridge,
    RecorderNativeEndpointList** out_list) {
    if (out_list == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    *out_list = nullptr;
    if (bridge == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }

#if !defined(_WIN32)
    return Reject(
        bridge,
        RECORDER_NATIVE_NOT_IMPLEMENTED,
        "Teams render-session probing is implemented only on Windows.");
#else
    ScopedCoInitialize com;
    if (FAILED(com.result()) && com.result() != RPC_E_CHANGED_MODE) {
        return Reject(
            bridge,
            RECORDER_NATIVE_CAPTURE_ERROR,
            "Initializing COM for the Teams render-session probe failed.");
    }

    ComPtr<IMMDeviceEnumerator> enumerator;
    HRESULT result = CoCreateInstance(
        __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
        __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(enumerator.Put()));
    if (FAILED(result)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_CAPTURE_ERROR,
            "Creating the Windows audio endpoint enumerator for the Teams render-session probe failed.");
    }

    ComPtr<IMMDeviceCollection> devices;
    result = enumerator->EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, devices.Put());
    if (FAILED(result)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_CAPTURE_ERROR,
            "Enumerating active render endpoints for the Teams render-session probe failed.");
    }

    UINT count = 0;
    result = devices->GetCount(&count);
    if (FAILED(result)) {
        return Reject(
            bridge,
            RECORDER_NATIVE_CAPTURE_ERROR,
            "Reading the active render endpoint count for the Teams render-session probe failed.");
    }

    try {
        auto list = std::make_unique<RecorderNativeEndpointList>();
        list->entries.reserve(count);
        for (UINT index = 0; index < count; ++index) {
            ComPtr<IMMDevice> device;
            if (FAILED(devices->Item(index, device.Put())) ||
                !EndpointHasActiveTeamsSession(device.Get())) {
                continue;
            }

            LPWSTR endpoint_id = nullptr;
            std::wstring friendly_name;
            const HRESULT id_result = device->GetId(&endpoint_id);
            const HRESULT name_result = SUCCEEDED(id_result)
                ? GetFriendlyEndpointName(device.Get(), &friendly_name)
                : id_result;
            if (FAILED(name_result)) {
                if (endpoint_id != nullptr) { CoTaskMemFree(endpoint_id); }
                continue;
            }

            const std::wstring endpoint_id_text(endpoint_id);
            RecorderNativeEndpointEntry entry;
            entry.flow = RECORDER_NATIVE_ENDPOINT_FLOW_RENDER;
            if (!WideToUtf8(endpoint_id_text, &entry.endpoint_id) ||
                !WideToUtf8(friendly_name, &entry.friendly_name)) {
                CoTaskMemFree(endpoint_id);
                return Reject(
                    bridge,
                    RECORDER_NATIVE_INTERNAL_ERROR,
                    "Converting a Teams render-session endpoint to UTF-8 failed.");
            }
            CoTaskMemFree(endpoint_id);
            list->entries.push_back(std::move(entry));
        }
        *out_list = list.release();
        return RECORDER_NATIVE_OK;
    } catch (const std::bad_alloc&) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INTERNAL_ERROR,
            "Allocating the Teams render-session endpoint snapshot failed.");
    } catch (...) {
        return Reject(
            bridge,
            RECORDER_NATIVE_INTERNAL_ERROR,
            "The Teams render-session probe failed unexpectedly.");
    }
#endif
}

extern "C" void recorder_native_endpoint_list_destroy(
    RecorderNativeEndpointList* list) {
    delete list;
}

extern "C" RecorderNativeResult recorder_native_endpoint_list_get_count(
    const RecorderNativeEndpointList* list,
    uint32_t* out_count) {
    if (list == nullptr || out_count == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
#if defined(_WIN32)
    if (list->entries.size() > std::numeric_limits<uint32_t>::max()) {
        *out_count = 0;
        return RECORDER_NATIVE_INTERNAL_ERROR;
    }
    *out_count = static_cast<uint32_t>(list->entries.size());
#else
    *out_count = 0;
#endif
    return RECORDER_NATIVE_OK;
}

extern "C" RecorderNativeResult recorder_native_endpoint_list_get(
    const RecorderNativeEndpointList* list,
    uint32_t index,
    uint32_t* out_flow,
    uint32_t* out_default_flags,
    const char** out_endpoint_id_utf8,
    const char** out_friendly_name_utf8) {
    if (out_flow != nullptr) {
        *out_flow = 0;
    }
    if (out_default_flags != nullptr) {
        *out_default_flags = 0;
    }
    if (out_endpoint_id_utf8 != nullptr) {
        *out_endpoint_id_utf8 = nullptr;
    }
    if (out_friendly_name_utf8 != nullptr) {
        *out_friendly_name_utf8 = nullptr;
    }
    if (list == nullptr || out_flow == nullptr || out_default_flags == nullptr ||
        out_endpoint_id_utf8 == nullptr || out_friendly_name_utf8 == nullptr) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
#if !defined(_WIN32)
    (void)index;
    return RECORDER_NATIVE_NOT_IMPLEMENTED;
#else
    if (index >= list->entries.size()) {
        return RECORDER_NATIVE_INVALID_ARGUMENT;
    }
    const RecorderNativeEndpointEntry& entry = list->entries[index];
    *out_flow = entry.flow;
    *out_default_flags = entry.default_flags;
    *out_endpoint_id_utf8 = entry.endpoint_id.c_str();
    *out_friendly_name_utf8 = entry.friendly_name.c_str();
    return RECORDER_NATIVE_OK;
#endif
}

extern "C" const char* recorder_native_get_last_error(
    const RecorderNativeBridge* bridge) {
    if (bridge == nullptr) {
        return kInvalidHandleError;
    }
    std::lock_guard<std::mutex> lock(bridge->mutex);
    return bridge->last_error.c_str();
}

extern "C" const char* recorder_native_version(void) {
    return kVersion;
}
