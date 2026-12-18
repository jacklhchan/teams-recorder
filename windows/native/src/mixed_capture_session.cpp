#include "mixed_capture_session.h"
#include "speech_tracks.h"

#include "linear_resampler.h"
#include "m4a_writer.h"
#include "mp4_mux_writer.h"
#include "mix_format_decoder.h"
#include "short_impulse_repair.h"
#include "system_render_headroom.h"
#include "process_loopback.h"
#include "selected_audio_session_facade.h"
#include "wasapi_capture.h"
#include "canonical_timeline.h"
#include "discontinuity_fade.h"
#include "dynamic_video_route.h"
#include "trusted_video_frame_hold.h"
#include "video_preview.h"
#include "session_duration_clock.h"
#include "video_pts_mapper.h"
#include "wgc_window_capture_session.h"

#include <windows.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <chrono>
#include <condition_variable>
#include <cwctype>
#include <deque>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <limits>
#include <thread>
#include <utility>
#include <vector>

static recorder::video::VideoPreview preview;

extern "C" __declspec(dllexport) int recorder_copy_video_preview(
    std::uintptr_t window, std::uint32_t pid, std::uint64_t created,
    unsigned char* pixels, unsigned size) {
    return preview.Copy({window, pid, created}, pixels, size) ? 1 : 0;
}

namespace recorder::bridge {
namespace {

constexpr std::uint32_t kFramesPerBlock = 960;  // 20 ms at 48 kHz.
constexpr std::uint64_t kBlock100ns = 200'000;
constexpr std::uint64_t kFirstDurableCheckpoint100ns = 20'000'000;  // 2 s.
// The fMP4 sink can retain one two-second fragment behind a marker while its
// on-disk prefix remains decodable. Seven-second checkpoints leave nearly one
// second of AAC-block rounding headroom under the ten-second crash tail bound.
constexpr std::uint64_t kDurableCheckpointInterval100ns = 70'000'000;  // 7 s.
constexpr std::size_t kMaxQueuedFrames = 48'000U * 4U;
constexpr auto kSourceSkewWait = std::chrono::milliseconds(60);
constexpr std::uint64_t kLiveMixerLatencyFrames = 4'800;  // 100 ms.
constexpr auto kVideoWakeInterval = std::chrono::milliseconds(20);

std::uint64_t CurrentQpc100ns() noexcept {
    LARGE_INTEGER counter{};
    LARGE_INTEGER frequency{};
    if (!QueryPerformanceCounter(&counter) ||
        !QueryPerformanceFrequency(&frequency) ||
        counter.QuadPart < 0 || frequency.QuadPart <= 0) {
        return 0;
    }

    constexpr std::uint64_t units_per_second = 10'000'000;
    const auto value = static_cast<std::uint64_t>(counter.QuadPart);
    const auto units = static_cast<std::uint64_t>(frequency.QuadPart);
    const auto seconds = value / units;
    const auto remainder = value % units;
    if (seconds > std::numeric_limits<std::uint64_t>::max() / units_per_second ||
        remainder > std::numeric_limits<std::uint64_t>::max() / units_per_second) {
        return 0;
    }
    return seconds * units_per_second + remainder * units_per_second / units;
}

std::string WideToUtf8(const std::wstring& value) {
    if (value.empty()) {
        return {};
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
        return "Windows audio error.";
    }

    std::string result(static_cast<std::size_t>(required), '\0');
    if (WideCharToMultiByte(
            CP_UTF8,
            WC_ERR_INVALID_CHARS,
            value.data(),
            static_cast<int>(value.size()),
            result.data(),
            required,
            nullptr,
            nullptr) <= 0) {
        return "Windows audio error.";
    }
    return result;
}

struct Source {
    std::unique_ptr<recorder::audio::WasapiCapture> capture;
    std::unique_ptr<teams_recorder::process_loopback::ProcessLoopbackCapture> process_capture;
    std::unique_ptr<recorder::format::MixFormat> format;
    std::unique_ptr<recorder::resample::LinearResampler> resampler;
    std::vector<std::uint8_t> format_bytes;
    std::deque<recorder::timeline::AudioChunk> queue;
    std::size_t queued_frames = 0;
    bool received_audio = false;
    bool disconnect_accounted = false;
    float level_peak = 0.0F;
    float level_rms = 0.0F;
    std::chrono::steady_clock::time_point last_level{};
    std::vector<float> decoded;
    std::uint64_t generation = 0;
    recorder::audio::ShortImpulseRepair impulse_repair;
    bool has_last_frame = false;
    float last_left = 0.0F;
    float last_right = 0.0F;
    selected_audio::MixedSourceRole role = selected_audio::MixedSourceRole::Primary;
    recorder::timeline::Source timeline_source = recorder::timeline::Source::Render;
};

struct RawAudioBlock {
    std::vector<std::uint8_t> bytes;
    std::vector<std::uint8_t> mix_format_bytes;
    std::uint32_t frame_count = 0;
    std::uint64_t device_position_frames = 0;
    std::uint64_t qpc_position = 0;
    bool silent = false;
    bool discontinuity = false;
    bool timestamp_error = false;
    bool event_driven = true;
    bool reconnected = false;
};

RawAudioBlock ToRaw(recorder::audio::AudioBlock&& block) {
    return {std::move(block.bytes), std::move(block.mix_format_bytes), block.frame_count,
            block.device_position_frames, block.qpc_position, block.silent,
            block.discontinuity, block.timestamp_error, block.event_driven, block.reconnected};
}

std::string HresultText(HRESULT value) {
    std::ostringstream text;
    text << "0x" << std::uppercase << std::hex << std::setw(8) << std::setfill('0')
         << static_cast<std::uint32_t>(value);
    return text.str();
}

std::string SupportLogText(std::wstring value) {
    // Friendly endpoint names are OS-provided, not application-controlled,
    // but normalise them before placing them in a single-line support log.
    // The shared-WASAPI initialization context may contain a persistent
    // endpoint ID after this marker, so do not surface that part.
    const auto endpoint_detail = value.find(L" (endpoint=");
    if (endpoint_detail != std::wstring::npos) {
        value.erase(endpoint_detail);
    }
    for (wchar_t& character : value) {
        if (character < L' ' || character == 0x7f) {
            character = L' ';
        }
    }
    while (!value.empty() && std::iswspace(value.front())) {
        value.erase(value.begin());
    }
    while (!value.empty() && std::iswspace(value.back())) {
        value.pop_back();
    }
    constexpr std::size_t kMaxSupportTextCharacters = 160;
    if (value.size() > kMaxSupportTextCharacters) {
        value.resize(kMaxSupportTextCharacters);
        value += L"...";
    }
    return WideToUtf8(value);
}

std::string CaptureSourceType(const selected_audio::MixedSourceRole role) {
    return role == selected_audio::MixedSourceRole::Primary
        ? "systemLoopback"
        : "microphone";
}

RawAudioBlock ToRaw(teams_recorder::process_loopback::ProcessLoopbackAudioBlock&& block) {
    return {std::move(block.bytes), std::move(block.mix_format_bytes), block.frame_count,
            block.device_position_frames, block.qpc_position, block.silent,
            block.discontinuity, false, block.event_driven};
}

}  // namespace

class MixedCaptureSession::Impl final {
public:
    ~Impl() {
        if (started_ || mixer_.joinable()) {
            (void)Stop();
        }
    }

    RecorderNativeResult Start(MixedCaptureSessionConfig config) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (started_ || mixer_.joinable()) {
                return FailLocked(
                    RECORDER_NATIVE_INVALID_STATE,
                    "Mixed capture is already started.");
            }

            config_ = std::move(config);
            ++session_generation_;
            render_ = {};
            microphone_ = {};
            render_.timeline_source = recorder::timeline::Source::Render;
            microphone_.timeline_source = recorder::timeline::Source::Microphone;
            render_.role = selected_audio::MixedSourceRole::Primary;
            microphone_.role = selected_audio::MixedSourceRole::OptionalMicrophone;
            render_.timeline_source = selected_audio::PrimaryFor(config_.target_process_id) ==
                    selected_audio::PrimarySource::SystemRender
                ? recorder::timeline::Source::Render
                : recorder::timeline::Source::Process;
            timeline_ = {};
            duration_clock_.Reset();
            next_output_frame_ = 0;
            stats_ = {};
            stats_.struct_size = sizeof(stats_);
            stats_.mode = config_.mode;
            stats_.output_sample_rate = 48'000;
            stats_.output_channels = 2;
            stats_.event_driven = 1;
            failure_ = RECORDER_NATIVE_OK;
            error_.clear();
            stop_requested_ = false;
            writer_ready_ = false;
            video_failed_ = false;
            video_error_.clear();
            video_target_error_.clear();
            audio_end_100ns_.store(0, std::memory_order_release);
            mp4_writer_.reset();
            video_capture_.reset();
            video_route_ = {};
            video_sample_written_.store(false, std::memory_order_release);
            video_target_was_enabled_.store(false, std::memory_order_release);
            black_video_frame_.clear();
            // Mute is a per-session routing choice.  A previous recording
            // must never leave the next session's selected microphone muted.
            paused_ = false;
            microphone_muted_ = false;
        }

        mixer_ = std::thread([this] { MixerThread(); });
        {
            std::unique_lock<std::mutex> lock(mutex_);
            ready_cv_.wait(lock, [this] { return writer_ready_; });
            if (failure_ != RECORDER_NATIVE_OK) {
                lock.unlock();
                mixer_.join();
                return failure_;
            }
        }

        {
            std::lock_guard<std::mutex> lock(mutex_);
            const auto qpc_origin = CurrentQpc100ns();
            if (qpc_origin != 0) timeline_.SetOrigin(qpc_origin);
            duration_clock_.Start();
        }

        const bool primary_started = selected_audio::PrimaryFor(config_.target_process_id) ==
                selected_audio::PrimarySource::SystemRender
            ? StartWasapiSource(render_, recorder::audio::EndpointFlow::Render,
                                config_.render_endpoint_id)
            : StartProcessSource(
                render_,
                config_.target_process_id,
                config_.expected_process_creation_time_100ns);
        if (!primary_started) {
            {
                std::lock_guard<std::mutex> lock(mutex_);
                FailLocked(
                    RECORDER_NATIVE_CAPTURE_ERROR,
                    SourceErrorText(render_));
                stop_requested_ = true;
                cv_.notify_all();
            }
            return Stop();
        }

        if (!config_.microphone_endpoint_id.empty() &&
            !StartWasapiSource(
                microphone_,
                recorder::audio::EndpointFlow::Capture,
                config_.microphone_endpoint_id)) {
            {
                std::lock_guard<std::mutex> lock(mutex_);
                FailLocked(
                    RECORDER_NATIVE_CAPTURE_ERROR,
                    SourceErrorText(microphone_));
                stop_requested_ = true;
                cv_.notify_all();
            }
            return Stop();
        }

        {
            std::lock_guard<std::mutex> lock(mutex_);
            started_ = true;
        }

        if (!config_.video_output_path.empty()) {
            InitializeBlackVideoFrame();
            video_ = std::thread([this] { VideoThread(); });
            if (config_.target_window_handle != 0 ||
                config_.target_window_process_id != 0 ||
                config_.target_window_process_creation_time_100ns != 0) {
                // Initial WGC is deliberately additive. If the target ceased
                // to be valid between UI admission and native activation,
                // preserve the active audio recording and begin with black
                // video rather than choosing any replacement window.
                (void)SetVideoTarget(
                    config_.target_window_handle,
                    config_.target_window_process_id,
                    config_.target_window_process_creation_time_100ns);
            }
        }
        return RECORDER_NATIVE_OK;
    }

    RecorderNativeResult Stop() {
        std::shared_ptr<recorder::video::WgcWindowCaptureSession> capture;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (!started_ && !mixer_.joinable()) {
                return failure_ == RECORDER_NATIVE_OK
                    ? RECORDER_NATIVE_INVALID_STATE
                    : failure_;
            }
            duration_clock_.Stop();
            stop_requested_ = true;
            video_route_.Disable();
            capture = std::move(video_capture_);
            cv_.notify_all();
            video_cv_.notify_all();
        }

        StopSource(render_);
        StopSource(microphone_);
        if (capture) capture->Stop();
        if (video_.joinable()) {
            video_.join();
        }
        if (mixer_.joinable()) {
            mixer_.join();
        }

        std::lock_guard<std::mutex> lock(mutex_);
        started_ = false;
        return failure_;
    }

    RecorderNativeResult SetVideoTarget(
        std::uintptr_t window_handle,
        std::uint32_t process_id,
        std::uint64_t process_creation_time_100ns) {
        const recorder::video::ExactWindowIdentity target{
            window_handle, process_id, process_creation_time_100ns};
        if (!target.IsUsable()) {
            return SetVideoTargetError(
                RECORDER_NATIVE_INVALID_ARGUMENT,
                "Exact-window video requires a complete HWND, PID, and process creation time.");
        }

        std::lock_guard<std::mutex> transition_lock(video_transition_mutex_);
        std::shared_ptr<recorder::video::WgcWindowCaptureSession> old_capture;
        std::uint64_t target_generation = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (!started_ || paused_ || stop_requested_ || config_.video_output_path.empty() ||
                video_failed_) {
                return SetVideoTargetErrorLocked(
                    RECORDER_NATIVE_INVALID_STATE,
                    "Exact-window video is unavailable outside an active A/V recording.");
            }
            target_generation = video_route_.BeginReplace();
            old_capture = std::move(video_capture_);
            video_target_error_.clear();
            video_cv_.notify_all();
        }

        // Stop and join the former WGC owner before starting a new target. The
        // route has already fenced its queue, so a concurrent video tick uses
        // black rather than any old window pixels during this interval.
        if (old_capture) old_capture->Stop();

        recorder::video::WgcWindowCaptureConfig config;
        config.target.window = reinterpret_cast<HWND>(window_handle);
        config.target.process_id = process_id;
        config.target.process_creation_time_100ns = process_creation_time_100ns;
        config.canvas_width = config_.video_width;
        config.canvas_height = config_.video_height;
        config.max_queued_frames = config_.video_frame_rate < 30 ? 1 : 3;
        auto capture = std::make_shared<recorder::video::WgcWindowCaptureSession>();
        const auto start = capture->Start(config);

        bool stale = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            stale = !started_ || stop_requested_ ||
                target_generation != video_route_.generation();
            if (!stale && start.succeeded()) {
                if (!video_route_.CommitReplace(target_generation, target)) {
                    stale = true;
                } else {
                    video_capture_ = capture;
                    video_target_was_enabled_.store(true, std::memory_order_release);
                    video_target_error_.clear();
                }
            }
            if (!stale && !start.succeeded()) {
                (void)video_route_.RejectReplace(target_generation);
                video_target_error_ = "The selected capture window could not start exact-window capture.";
            }
            video_cv_.notify_all();
        }
        if (stale) {
            capture->Stop();
            return SetVideoTargetError(
                RECORDER_NATIVE_INVALID_STATE,
                "The recording stopped or another target request superseded this exact-window update.");
        }
        if (!start.succeeded()) {
            return SetVideoTargetError(
                RECORDER_NATIVE_CAPTURE_ERROR,
                "The selected capture window could not start exact-window capture.");
        }
        return RECORDER_NATIVE_OK;
    }

    RecorderNativeResult DisableVideoTarget() {
        std::lock_guard<std::mutex> transition_lock(video_transition_mutex_);
        std::shared_ptr<recorder::video::WgcWindowCaptureSession> capture;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (!started_ || stop_requested_ || config_.video_output_path.empty()) {
                return SetVideoTargetErrorLocked(
                    RECORDER_NATIVE_INVALID_STATE,
                    "Exact-window video is unavailable outside an active A/V recording.");
            }
            video_route_.Disable();
            capture = std::move(video_capture_);
            video_target_error_.clear();
            video_cv_.notify_all();
        }
        if (capture) capture->Stop();
        return RECORDER_NATIVE_OK;
    }

    RecorderNativeResult SetRecordingPaused(bool paused) {
        bool detach = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (!started_ || stop_requested_) return RECORDER_NATIVE_INVALID_STATE;
            paused_ = paused;
            if (paused) {
                for (auto* source : { &render_, &microphone_ }) {
                    source->queue.clear();
                    source->queued_frames = 0;
                    source->has_last_frame = false;
                    source->format.reset();
                    source->resampler.reset();
                    source->level_peak = source->level_rms = 0.0F;
                }
                detach = !config_.video_output_path.empty();
            }
        }
        // A resume must go through fresh window identity validation.
        return detach ? DisableVideoTarget() : RECORDER_NATIVE_OK;
    }

    RecorderNativeResult SetMicrophoneMuted(bool muted) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!started_ || !microphone_.capture) {
            error_ = "Microphone mute is available only during mixed capture with a microphone.";
            return RECORDER_NATIVE_INVALID_STATE;
        }

        microphone_muted_ = muted;
        if (microphone_muted_) {
            // WASAPI continues to deliver microphone packets. Drop any audio
            // already waiting to be mixed, then discard future packets in the
            // callback so the bounded queue cannot grow while muted.
            microphone_.queue.clear();
            microphone_.queued_frames = 0;
            microphone_.has_last_frame = false;
            microphone_.format.reset();
            microphone_.resampler.reset();
        }
        cv_.notify_one();
        return RECORDER_NATIVE_OK;
    }

    RecorderNativeResult SetMicrophonePcmCallback(
        RecorderNativeMicrophonePcmCallback callback,
        void* context) {
        if (callback == nullptr && context != nullptr) {
            return RECORDER_NATIVE_INVALID_ARGUMENT;
        }
        std::lock_guard<std::mutex> lock(mutex_);
        microphone_pcm_callback_ = callback;
        microphone_pcm_context_ = context;
        return RECORDER_NATIVE_OK;
    }

    RecorderNativeResult health_result() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return failure_;
    }

    RecorderNativeStats stats() const {
        std::lock_guard<std::mutex> lock(mutex_);
        RecorderNativeStats result = stats_;
        // The stable ABI names the primary-source diagnostics "render". For
        // selected-process sessions expose the same slots from Process so the
        // caller still receives drift/gap fault evidence without an ABI fork.
        const auto primary_timeline_source = config_.target_process_id == 0
            ? recorder::timeline::Source::Render
            : recorder::timeline::Source::Process;
        const auto& render_counters = timeline_.counters(primary_timeline_source);
        result.render_drift_corrections = render_counters.drift_corrections;
        result.render_late_packets = render_counters.late_packets;
        result.render_late_frames_dropped = render_counters.late_frames_dropped;
        result.render_queue_overflows = render_counters.queue_overflows;
        result.render_source_disconnects = render_counters.source_disconnects;
        result.render_discontinuities = render_counters.discontinuities;
        const auto& microphone_counters = timeline_.counters(recorder::timeline::Source::Microphone);
        result.microphone_drift_corrections = microphone_counters.drift_corrections;
        result.microphone_late_packets = microphone_counters.late_packets;
        result.microphone_late_frames_dropped = microphone_counters.late_frames_dropped;
        result.microphone_queue_overflows = microphone_counters.queue_overflows;
        result.microphone_source_disconnects = microphone_counters.source_disconnects;
        result.microphone_discontinuities = microphone_counters.discontinuities;
        // A silent loopback can stop delivering packets altogether.
        const auto cutoff = std::chrono::steady_clock::now() - std::chrono::seconds(1);
        result.primary_level_peak = render_.last_level >= cutoff ? render_.level_peak : 0.0F;
        result.primary_level_rms = render_.last_level >= cutoff ? render_.level_rms : 0.0F;
        result.microphone_level_peak = microphone_.last_level >= cutoff ? microphone_.level_peak : 0.0F;
        result.microphone_level_rms = microphone_.last_level >= cutoff ? microphone_.level_rms : 0.0F;
        return result;
    }

    std::string last_error() const {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!error_.empty()) return error_;
        if (!video_error_.empty()) return video_error_;
        return video_target_error_;
    }

private:
    bool StartWasapiSource(
        Source& source,
        recorder::audio::EndpointFlow flow,
        const std::wstring& endpoint_id) {
        source.capture = std::make_unique<recorder::audio::WasapiCapture>();
        recorder::audio::CaptureRequest request;
        request.flow = flow;
        request.endpoint_id = endpoint_id;
        Source* const source_pointer = &source;
        const std::uint64_t generation = session_generation_;
        source.generation = generation;
        return source.capture->Start(
            std::move(request),
            [this, source_pointer, generation](recorder::audio::AudioBlock&& block) {
                ProcessBlock(*source_pointer, generation, ToRaw(std::move(block)));
            });
    }

    bool StartProcessSource(
        Source& source,
        std::uint32_t target_process_id,
        std::uint64_t expected_process_creation_time_100ns) {
        source.process_capture =
            std::make_unique<teams_recorder::process_loopback::ProcessLoopbackCapture>();
        teams_recorder::process_loopback::ProcessLoopbackCaptureRequest request;
        request.target_process_id = target_process_id;
        request.expected_process_creation_time_100ns = expected_process_creation_time_100ns;
        Source* const source_pointer = &source;
        const std::uint64_t generation = session_generation_;
        source.generation = generation;
        return source.process_capture->Start(
            request,
            [this, source_pointer, generation](
                teams_recorder::process_loopback::ProcessLoopbackAudioBlock&& block) {
                ProcessBlock(*source_pointer, generation, ToRaw(std::move(block)));
            });
    }

    std::string SourceErrorText(const Source& source) const {
        if (source.capture) {
            const auto error = source.capture->last_error();
            std::ostringstream diagnostic;
            diagnostic << "source=" << CaptureSourceType(source.role)
                       << "; stage=" << SupportLogText(error.stage)
                       << "; hresult=" << HresultText(error.hresult)
                       << "; deviceInvalidated="
                       << (error.device_invalidated ? "true" : "false");
            if (!error.endpoint_name.empty()) {
                diagnostic << "; endpointName=" << SupportLogText(error.endpoint_name);
            }
            // Endpoint IDs are persistent device identifiers. Keep them in
            // the in-memory capture object for native debugging, but never
            // copy them into an error string that the application may retain
            // or export as a support log.
            return diagnostic.str();
        }
        if (source.process_capture) {
            const auto error = source.process_capture->last_error();
            std::ostringstream diagnostic;
            diagnostic << "source=selectedProcess"
                       << "; stage=" << SupportLogText(error.message)
                       << "; hresult=" << HresultText(error.hresult);
            return diagnostic.str();
        }
        return "source=unknown; stage=creating mixed audio source; hresult=0x80004005";
    }

    void StopSource(Source& source) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            ++source.generation;  // Reject callbacks that outlive this session.
        }
        if (source.capture) {
            source.capture->Stop();
            if (source.capture->last_error().device_invalidated) {
                std::lock_guard<std::mutex> lock(mutex_);
                timeline_.MarkDisconnected(source.timeline_source);
            }
        }
        if (source.process_capture) {
            source.process_capture->Stop();
            if (source.process_capture->last_error().device_invalidated) {
                std::lock_guard<std::mutex> lock(mutex_);
                timeline_.MarkDisconnected(source.timeline_source);
            }
        }
    }

    RecorderNativeResult FailLocked(
        RecorderNativeResult result,
        std::string text) {
        if (failure_ == RECORDER_NATIVE_OK) {
            failure_ = result;
            error_ = std::move(text);
            // Stop accepting ingress immediately.  The mixer is still allowed
            // to drain the bounded queues below before it closes the backup.
            duration_clock_.Stop();
            stop_requested_ = true;
            cv_.notify_all();
        }
        return result;
    }

    void ProcessBlock(
        Source& source, std::uint64_t generation, RawAudioBlock block) noexcept {
        try {
            std::lock_guard<std::mutex> lock(mutex_);
            if (!selected_audio::AcceptsCallback(source.generation, generation) ||
                failure_ != RECORDER_NATIVE_OK || stop_requested_) {
                return;
            }

            if (block.reconnected) {
                timeline_.MarkDisconnected(source.timeline_source);
                source.format.reset();
                source.resampler.reset();
                source.has_last_frame = false;
            }
            const bool discard_muted_microphone =
                &source == &microphone_ && microphone_muted_;
            if (paused_ || discard_muted_microphone) {
                // Receiving this callback has drained the packet from WASAPI.
                // Do not normalize or enqueue it while the microphone is muted.
                if (stats_.packets == 0) {
                    stats_.first_qpc_100ns = block.qpc_position;
                }
                ++stats_.packets;
                stats_.input_frames += block.frame_count;
                stats_.silent_packets += block.silent ? 1U : 0U;
                stats_.discontinuities += block.discontinuity ? 1U : 0U;
                stats_.last_qpc_100ns = block.qpc_position;
                stats_.event_driven = stats_.event_driven != 0 && block.event_driven
                    ? 1U
                    : 0U;
                source.level_peak = 0.0F;
                source.level_rms = 0.0F;
                return;
            }

            if (!source.format) {
                recorder::format::MixFormat decoded_format;
                recorder::format::DecodeError decode_error;
                if (!recorder::format::DecodeMixFormat(
                        block.mix_format_bytes.data(),
                        block.mix_format_bytes.size(),
                        &decoded_format,
                        &decode_error)) {
                    FailLocked(
                        RECORDER_NATIVE_UNSUPPORTED_FORMAT,
                        "A mixed source returned an unsupported format.");
                    return;
                }

                source.format =
                    std::make_unique<recorder::format::MixFormat>(decoded_format);
                source.format_bytes = block.mix_format_bytes;
                source.resampler =
                    std::make_unique<recorder::resample::LinearResampler>(
                        decoded_format.sample_rate,
                        decoded_format.channels);
                if (stats_.source_sample_rate == 0) {
                    stats_.source_sample_rate = decoded_format.sample_rate;
                    stats_.source_channels = decoded_format.channels;
                }
            } else if (source.format_bytes != block.mix_format_bytes) {
                FailLocked(
                    RECORDER_NATIVE_UNSUPPORTED_FORMAT,
                    "A mixed source changed format during recording.");
                return;
            }

            recorder::format::CapturePacketView packet;
            packet.data = block.bytes.empty() ? nullptr : block.bytes.data();
            packet.byte_count = block.bytes.size();
            packet.frame_count = block.frame_count;
            packet.silent = block.silent;

            auto& decoded = source.decoded;
            decoded.clear();
            std::vector<float> normalized;
            recorder::format::DecodeError decode_error;
            if (!recorder::format::ConvertPacketToInterleavedFloat(
                    *source.format,
                    packet,
                    &decoded,
                    &decode_error) ||
                source.resampler->Process(
                    decoded.data(),
                    block.frame_count,
                    &normalized) != recorder::resample::Error::Ok) {
                FailLocked(
                    RECORDER_NATIVE_UNSUPPORTED_FORMAT,
                    "Normalizing a mixed source failed.");
                return;
            }

            if (!normalized.empty()) {
                const bool is_system_output =
                    &source == &render_ && config_.target_process_id == 0;
                if (is_system_output) {
                    recorder::audio::ApplySystemRenderHeadroom(
                        normalized.data(), normalized.size());
                }
                source.impulse_repair.Process(
                    normalized.data(), normalized.size() / 2U, block.discontinuity);
                source.last_level = std::chrono::steady_clock::now();
                double sum_of_squares = 0.0;
                source.level_peak = 0.0F;
                for (const float sample : normalized) {
                    const float magnitude = std::abs(sample);
                    source.level_peak = std::max(source.level_peak, magnitude);
                    sum_of_squares += static_cast<double>(sample) * sample;
                }
                source.level_rms = static_cast<float>(std::sqrt(
                    sum_of_squares / static_cast<double>(normalized.size())));
                const std::size_t frame_count = normalized.size() / 2U;
                const auto placement = timeline_.Place(
                    source.timeline_source,
                    block.qpc_position,
                    block.device_position_frames,
                    source.format->sample_rate,
                    frame_count,
                    block.discontinuity,
                    !block.timestamp_error);
                if (placement.late_frames_dropped >= frame_count) {
                    // This packet belongs wholly to media already emitted.
                    // Never move it forward: doing so would duplicate audio.
                    normalized.clear();
                }
                if (placement.late_frames_dropped > 0 &&
                    placement.late_frames_dropped < frame_count) {
                    normalized.erase(
                        normalized.begin(),
                        normalized.begin() + static_cast<std::ptrdiff_t>(
                            placement.late_frames_dropped * 2U));
                }
                const auto discontinuity_edge = block.discontinuity
                    ? recorder::timeline::DiscontinuityEdge::SourceDiscontinuity
                    : recorder::timeline::DiscontinuityEdge::None;
                const bool has_continuous_previous =
                    source.has_last_frame && placement.silence_before_frames == 0;
                recorder::timeline::ApplyCrossfadeAtDiscontinuity(
                    normalized.data(), normalized.size() / 2U, discontinuity_edge,
                    source.last_left, source.last_right, has_continuous_previous);
                const std::size_t accepted_frame_count = normalized.size() / 2U;
                while (source.queued_frames + accepted_frame_count > kMaxQueuedFrames &&
                       !source.queue.empty()) {
                    const recorder::timeline::AudioChunk& discarded = source.queue.front();
                    source.queued_frames -=
                        discarded.samples.size() / 2U - discarded.offset_frames;
                    source.queue.pop_front();
                    ++stats_.discontinuities;
                    timeline_.MarkQueueOverflow(source.timeline_source);
                }

                if (accepted_frame_count > kMaxQueuedFrames ||
                    source.queued_frames + accepted_frame_count > kMaxQueuedFrames) {
                    FailLocked(
                        RECORDER_NATIVE_INTERNAL_ERROR,
                        "The mixed audio queue exceeded its bounded capacity.");
                    return;
                }

                if (accepted_frame_count > 0) {
                    source.last_left = normalized[normalized.size() - 2U];
                    source.last_right = normalized[normalized.size() - 1U];
                    source.has_last_frame = true;
                    source.queued_frames += accepted_frame_count;
                    source.queue.push_back({std::move(normalized), placement.frame, 0});
                    source.received_audio = true;
                    cv_.notify_one();
                }
            } else {
                source.level_peak = 0.0F;
                source.level_rms = 0.0F;
            }

            if (stats_.packets == 0) {
                stats_.first_qpc_100ns = block.qpc_position;
            }
            ++stats_.packets;
            stats_.input_frames += block.frame_count;
            stats_.silent_packets += block.silent ? 1U : 0U;
            stats_.discontinuities += block.discontinuity ? 1U : 0U;
            stats_.last_qpc_100ns = block.qpc_position;
            stats_.event_driven = stats_.event_driven != 0 && block.event_driven
                ? 1U
                : 0U;
        } catch (...) {
            std::lock_guard<std::mutex> lock(mutex_);
            FailLocked(
                RECORDER_NATIVE_INTERNAL_ERROR,
                "Mixed capture callback failed.");
        }
    }

    std::uint64_t OutputFrameLimitLocked() const {
        const bool final_limit = stop_requested_ || failure_ != RECORDER_NATIVE_OK;
        std::uint64_t limit = duration_clock_.DueFrames(
            recorder::timeline::SessionDurationClock::Clock::now(),
            final_limit ? 0 : kLiveMixerLatencyFrames);
        if (final_limit && limit % kFramesPerBlock != 0) {
            limit += kFramesPerBlock - limit % kFramesPerBlock;
        }
        return limit;
    }

    void DetectUnexpectedDisconnectLocked(Source& source) {
        const bool running = source.capture ? source.capture->is_running()
            : source.process_capture && source.process_capture->is_running();
        // The mixer is deliberately brought up before either capture source so
        // it can create the crash-safe sink.  During that startup window a
        // source object can exist while WasapiCapture::Start is still waiting
        // for its worker to publish running_=true.  Treating that transient as
        // a disconnect races successful startup and truncates the recording.
        // CaptureSession already gates this same health check on started_.
        if (!started_ || (!source.capture && !source.process_capture) || running || stop_requested_ ||
            source.disconnect_accounted) {
            return;
        }
        source.disconnect_accounted = true;
        timeline_.MarkDisconnected(source.timeline_source);
        // The microphone was explicitly optional at start. It can be removed,
        // disabled, or rejected by a driver after a valid start; preserve the
        // completed Teams/system audio and leave missing microphone frames as
        // silence rather than converting this into a destructive session fault.
        if (!selected_audio::DisconnectFailsSession(source.role)) {
            return;
        }
        FailLocked(
            RECORDER_NATIVE_CAPTURE_ERROR,
            std::string("The primary mixed audio source stopped unexpectedly. ") +
                SourceErrorText(source));
    }

    void MarkVideoFailure(std::string detail) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!video_failed_) {
            video_failed_ = true;
            video_error_ = std::move(detail);
            video_cv_.notify_all();
        }
    }

    RecorderNativeResult SetVideoTargetError(RecorderNativeResult result,
                                             const char* detail) {
        std::lock_guard<std::mutex> lock(mutex_);
        return SetVideoTargetErrorLocked(result, detail);
    }

    RecorderNativeResult SetVideoTargetErrorLocked(RecorderNativeResult result,
                                                   const char* detail) {
        video_target_error_ = detail;
        return result;
    }

    void InitializeBlackVideoFrame() {
        const std::size_t luma_bytes =
            static_cast<std::size_t>(config_.video_width) * config_.video_height;
        const std::size_t total_bytes = luma_bytes + luma_bytes / 2U;
        black_video_frame_.assign(total_bytes, static_cast<std::uint8_t>(128U));
        std::fill_n(black_video_frame_.begin(), luma_bytes,
                    static_cast<std::uint8_t>(16U));
    }

    void MarkVideoTargetLost(
        const std::shared_ptr<recorder::video::WgcWindowCaptureSession>& capture,
        std::uint64_t generation) {
        std::shared_ptr<recorder::video::WgcWindowCaptureSession> detached;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (video_capture_ != capture ||
                !video_route_.MarkTargetLost(generation)) {
                return;
            }
            detached = std::move(video_capture_);
            video_target_error_ = "The selected capture window closed or changed; video is now privacy-black.";
            video_cv_.notify_all();
        }
        if (detached) detached->Stop();
    }

    void VideoThread() noexcept {
        try {
            const auto fps = config_.video_frame_rate == 0 ? 30U : config_.video_frame_rate;
            std::uint64_t frame_number = 0;
            std::uint64_t next_timestamp = 0;
            recorder::video::WgcNv12Frame held_frame;
            recorder::video::TrustedVideoFrameHold frame_hold;
            for (;;) {
                const auto frame_duration =
                    ((frame_number + 1) * 10'000'000ULL / fps) - next_timestamp;
                std::shared_ptr<recorder::video::WgcWindowCaptureSession> capture;
                recorder::video::ExactWindowIdentity target;
                std::uint64_t target_generation = 0;
                bool stopping = false;
                {
                    std::unique_lock<std::mutex> lock(mutex_);
                    const auto can_emit = [&] {
                        const auto audio_end = audio_end_100ns_.load(std::memory_order_acquire);
                        return next_timestamp + frame_duration <= audio_end;
                    };
                    if (!can_emit() && !stop_requested_) {
                        video_cv_.wait_for(lock, kVideoWakeInterval, [this, &can_emit] {
                            return stop_requested_ || can_emit();
                        });
                    }
                    stopping = stop_requested_;
                    const auto audio_end = audio_end_100ns_.load(std::memory_order_acquire);
                    if (next_timestamp + frame_duration > audio_end) {
                        if (stopping) break;
                        continue;
                    }
                    capture = video_capture_;
                    target_generation = video_route_.generation();
                    // The only identity accepted by this thread is the one
                    // committed by SetVideoTarget after WGC revalidation.
                    // A zero target is intentionally the privacy-black path.
                    if (capture) target = video_route_.identity();
                }

                bool use_target_frame = false;
                bool fresh_frame = false;
                recorder::video::WgcNv12Frame frame;
                const recorder::video::WgcNv12Frame* frame_to_write = nullptr;
                if (capture) {
                    if (!capture->IsRunning()) {
                        frame_hold.Forget();
                        held_frame = {};
                        MarkVideoTargetLost(capture, target_generation);
                    } else if (capture->TryPopFrame(&frame)) {
                        const auto frame_pool_epoch =
                            capture->Stats().frame_pool_recreations;
                        std::lock_guard<std::mutex> lock(mutex_);
                        // Recheck after the pop. A target change may have
                        // completed while WGC was copying this frame.
                        use_target_frame = video_capture_ == capture &&
                            frame.frame_pool_epoch == frame_pool_epoch &&
                            video_route_.AllowsFrame(target_generation, target);
                        if (use_target_frame) {
                            fresh_frame = true;
                            held_frame = std::move(frame);
                            frame_hold.Remember(
                                reinterpret_cast<std::uintptr_t>(capture.get()),
                                target_generation, target,
                                held_frame.frame_pool_epoch);
                            frame_to_write = &held_frame;
                        } else {
                            frame_hold.Forget();
                            held_frame = {};
                        }
                    } else {
                        const auto frame_pool_epoch =
                            capture->Stats().frame_pool_recreations;
                        std::lock_guard<std::mutex> lock(mutex_);
                        const bool route_allows_frame =
                            video_capture_ == capture &&
                            video_route_.AllowsFrame(target_generation, target);
                        // WGC is change-driven and may not produce a new frame
                        // for every fixed-rate MP4 sample. Repeating the last
                        // owned, exact-window frame is normal video timing;
                        // inserting black here would make static Teams content
                        // alternate between the target and privacy black.
                        use_target_frame = frame_hold.CanRepeat(
                            reinterpret_cast<std::uintptr_t>(capture.get()),
                            target_generation, target, frame_pool_epoch,
                            route_allows_frame, capture->IsRunning());
                        if (use_target_frame) {
                            frame_to_write = &held_frame;
                        } else {
                            frame_hold.Forget();
                            held_frame = {};
                        }
                    }
                } else {
                    frame_hold.Forget();
                    held_frame = {};
                }

                const std::uint8_t* bytes = use_target_frame
                    ? frame_to_write->bytes.data() : black_video_frame_.data();
                const std::uint32_t stride = use_target_frame
                    ? frame_to_write->stride : config_.video_width;
                std::lock_guard<std::mutex> writer_lock(mp4_mutex_);
                if (!mp4_writer_ || video_failed_) break;
                std::string detail;
                if (mp4_writer_->WriteVideoNv12(
                        bytes, stride, next_timestamp, frame_duration,
                        &detail) != recorder::mp4::Error::Ok) {
                    MarkVideoFailure("Writing the privacy-safe MP4 video frame failed.");
                    break;
                }
                if (use_target_frame) {
                    preview.Publish(target, bytes, stride, config_.video_width, config_.video_height);
                } else {
                    preview.Clear();
                }
                // This is intentionally recorded only after the exact-window
                // frame has reached the muxer. A committed WGC target alone,
                // or any privacy-black continuity frame, is not evidence that
                // the completed MP4 contains captured Teams pixels.
                if (fresh_frame) {
                    std::lock_guard<std::mutex> lock(mutex_);
                    ++stats_.captured_window_frames;
                }
                video_sample_written_.store(true, std::memory_order_release);
                next_timestamp += frame_duration;
                ++frame_number;
            }
        } catch (...) {
            MarkVideoFailure("The privacy-safe video worker failed.");
        }
        preview.Clear();
    }

    void MixerThread() noexcept {
        try {
            MixerThreadCore();
        } catch (...) {
            std::lock_guard<std::mutex> lock(mutex_);
            FailLocked(RECORDER_NATIVE_INTERNAL_ERROR,
                       "The mixed recorder worker failed unexpectedly.");
            writer_ready_ = true;
            ready_cv_.notify_all();
        }
    }

    void MixerThreadCore() {
        std::string detail;
        recorder::m4a::Error writer_error;
        auto writer = config_.audio_output_is_work_file
            ? recorder::m4a::Writer::CreateWorkFile(
                config_.output_path, config_.aac_bitrate_bps,
                &writer_error, &detail)
            : recorder::m4a::Writer::Create(
                config_.output_path, config_.aac_bitrate_bps,
                &writer_error, &detail);
        bool audio_safety_healthy = writer != nullptr;
        bool wrote_audio_safety = false;

        if (!config_.video_output_path.empty()) {
            recorder::mp4::Config video_config;
            // The managed session store already owns publication from
            // recording.partial.mp4 to recording.mp4. Write that exact work
            // file instead of inventing recording.partial.mp4.partial.
            video_config.final_path = config_.video_output_path;
            video_config.work_path = config_.video_output_path;
            video_config.width = config_.video_width;
            video_config.height = config_.video_height;
            video_config.frame_rate = config_.video_frame_rate;
            video_config.video_bitrate_bps = config_.video_bitrate_bps;
            video_config.audio_bitrate_bps = config_.aac_bitrate_bps;
            recorder::mp4::Error video_error;
            auto mp4 = recorder::mp4::Writer::Create(
                video_config, &video_error, &detail);
            if (!mp4) {
                MarkVideoFailure("Could not create the selected-window fragmented MP4 writer.");
            } else {
                std::lock_guard<std::mutex> writer_lock(mp4_mutex_);
                mp4_writer_ = std::move(mp4);
            }
        }

        {
            std::lock_guard<std::mutex> writer_lock(mp4_mutex_);
            if (!audio_safety_healthy && !mp4_writer_) {
                std::lock_guard<std::mutex> lock(mutex_);
                FailLocked(RECORDER_NATIVE_IO_ERROR, detail);
                writer_ready_ = true;
                ready_cv_.notify_all();
                return;
            }
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            writer_ready_ = true;
            ready_cv_.notify_all();
        }

        std::uint64_t output_time_100ns = 0;
        std::uint64_t next_checkpoint_100ns = kFirstDurableCheckpoint100ns;
        bool wrote_block = false;
        std::vector<float> block(kFramesPerBlock * 2U, 0.0F);
        std::unique_ptr<SpeechTracks> tracks;
        if (config_.audio_output_is_work_file && config_.split_tracks) {
            try {
                tracks = std::make_unique<SpeechTracks>(
                    config_.output_path.parent_path() / L"speech-tracks.s16le");
            } catch (...) { /* Optional backup cannot prevent primary recording. */ }
        }
        std::vector<float> microphone_block(kFramesPerBlock * 2U, 0.0F);
        for (;;) {
            std::fill(block.begin(), block.end(), 0.0F);
            std::fill(microphone_block.begin(), microphone_block.end(), 0.0F);
            RecorderNativeMicrophonePcmCallback microphone_callback = nullptr;
            void* microphone_context = nullptr;
            bool publish_microphone = false;
            {
                std::unique_lock<std::mutex> lock(mutex_);
                cv_.wait_for(lock, kSourceSkewWait, [this] {
                    return stop_requested_ || failure_ != RECORDER_NATIVE_OK ||
                        next_output_frame_ + kFramesPerBlock <= OutputFrameLimitLocked();
                });
                DetectUnexpectedDisconnectLocked(render_);
                DetectUnexpectedDisconnectLocked(microphone_);
                const bool should_emit =
                    next_output_frame_ + kFramesPerBlock <= OutputFrameLimitLocked();
                if (!should_emit) {
                    if (stop_requested_ || failure_ != RECORDER_NATIVE_OK) break;
                    continue;
                }
                recorder::timeline::MixFrames(
                    &render_.queue, &render_.queued_frames,
                    next_output_frame_, block.data(), kFramesPerBlock);
                recorder::timeline::MixFrames(
                    &microphone_.queue, &microphone_.queued_frames,
                    next_output_frame_, microphone_block.data(), kFramesPerBlock);
                microphone_callback = microphone_pcm_callback_;
                microphone_context = microphone_pcm_context_;
                publish_microphone = microphone_.capture != nullptr;
            }

            // The tap is deliberately outside the session lock. Managed code
            // may only copy/enqueue here; a slow consumer cannot hold capture
            // ingress or the canonical timeline mutex.
            if (publish_microphone && microphone_callback != nullptr) {
                microphone_callback(
                    microphone_block.data(),
                    kFramesPerBlock,
                    48'000,
                    microphone_context);
            }

            static_assert(kFramesPerBlock == 960);
            if (tracks) tracks->Push(block.data(), microphone_block.data());
            for (std::size_t index = 0; index < block.size(); ++index) {
                block[index] = std::tanh(block[index] + microphone_block[index]);
            }
            if (audio_safety_healthy &&
                writer->WriteFrames(block.data(), kFramesPerBlock,
                                    output_time_100ns, &detail) !=
                    recorder::m4a::Error::Ok) {
                audio_safety_healthy = false;
            } else if (audio_safety_healthy) {
                wrote_audio_safety = true;
            }

            {
                std::lock_guard<std::mutex> writer_lock(mp4_mutex_);
                if (mp4_writer_ && !video_failed_) {
                    if (mp4_writer_->WriteAudioFrames(
                            block.data(), kFramesPerBlock, output_time_100ns,
                            &detail) != recorder::mp4::Error::Ok) {
                        MarkVideoFailure("Writing selected-window MP4 audio failed.");
                    }
                }
            }

            wrote_block = true;
            output_time_100ns += kBlock100ns;
            audio_end_100ns_.store(output_time_100ns, std::memory_order_release);
            video_cv_.notify_one();
            {
                std::lock_guard<std::mutex> lock(mutex_);
                stats_.output_frames += kFramesPerBlock;
                next_output_frame_ += kFramesPerBlock;
                for (const float sample : block) {
                    stats_.peak = (std::max)(stats_.peak, std::abs(sample));
                }
            }

            if (output_time_100ns >= next_checkpoint_100ns) {
                if (audio_safety_healthy) {
                    recorder::m4a::DurableCheckpoint checkpoint;
                    if (writer->CreateDurableCheckpoint(
                            output_time_100ns, &checkpoint, &detail) ==
                        recorder::m4a::Error::Ok) {
                        std::lock_guard<std::mutex> lock(mutex_);
                        stats_.audio_durable_checkpoint_sequence = checkpoint.sequence;
                        stats_.audio_durable_checkpoint_bytes = checkpoint.file_size_bytes;
                        stats_.audio_durable_checkpoint_100ns = checkpoint.media_time_100ns;
                    } else {
                        audio_safety_healthy = false;
                    }
                }
                {
                    std::lock_guard<std::mutex> writer_lock(mp4_mutex_);
                    if (mp4_writer_ && !video_failed_ &&
                        video_target_was_enabled_.load(std::memory_order_acquire)) {
                        recorder::mp4::DurableCheckpoint checkpoint;
                        if (mp4_writer_->CreateDurableCheckpoint(
                                output_time_100ns, &checkpoint, &detail) ==
                            recorder::mp4::Error::Ok) {
                            std::lock_guard<std::mutex> lock(mutex_);
                            stats_.video_durable_checkpoint_sequence = checkpoint.sequence;
                            stats_.video_durable_checkpoint_bytes = checkpoint.file_size_bytes;
                            stats_.video_durable_checkpoint_100ns = checkpoint.media_time_100ns;
                        } else {
                            MarkVideoFailure("Durably checkpointing selected-window MP4 failed.");
                        }
                    }
                }
                do {
                    next_checkpoint_100ns += kDurableCheckpointInterval100ns;
                } while (next_checkpoint_100ns <= output_time_100ns);
            }

            if (!audio_safety_healthy &&
                (config_.video_output_path.empty() || video_failed_)) {
                std::lock_guard<std::mutex> lock(mutex_);
                FailLocked(RECORDER_NATIVE_IO_ERROR,
                           "Both fragmented recording writers became unavailable.");
                break;
            }
        }

        bool failed = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            failed = failure_ != RECORDER_NATIVE_OK;
        }
        if (failed) {
            if (writer) {
                if (wrote_audio_safety) (void)writer->FinalizeForRecovery(&detail);
                else writer->Abort();
            }
            std::lock_guard<std::mutex> writer_lock(mp4_mutex_);
            if (mp4_writer_) {
                mp4_writer_->Abort();
                mp4_writer_.reset();
            }
            return;
        }

        if (!wrote_block) {
            const std::vector<float> silence(kFramesPerBlock * 2U, 0.0F);
            if (audio_safety_healthy &&
                writer->WriteFrames(silence.data(), kFramesPerBlock, 0, &detail) ==
                    recorder::m4a::Error::Ok) {
                wrote_audio_safety = true;
            } else {
                audio_safety_healthy = false;
            }
            {
                std::lock_guard<std::mutex> writer_lock(mp4_mutex_);
                if (mp4_writer_ && !video_failed_ &&
                    mp4_writer_->WriteAudioFrames(
                        silence.data(), kFramesPerBlock, 0, &detail) !=
                        recorder::mp4::Error::Ok) {
                    MarkVideoFailure("Writing the final privacy-safe MP4 audio failed.");
                }
            }
            std::lock_guard<std::mutex> lock(mutex_);
            stats_.output_frames += kFramesPerBlock;
        }

        bool audio_finalized = false;
        if (writer) {
            if (audio_safety_healthy && wrote_audio_safety &&
                writer->Finalize(&detail) == recorder::m4a::Error::Ok) {
                audio_finalized = true;
            } else if (wrote_audio_safety) {
                (void)writer->FinalizeForRecovery(&detail);
            } else {
                writer->Abort();
            }
        }

        bool video_finalized = false;
        {
            std::lock_guard<std::mutex> writer_lock(mp4_mutex_);
            if (mp4_writer_) {
                if (!video_target_was_enabled_.load(std::memory_order_acquire)) {
                    mp4_writer_->Discard();
                } else if (!video_failed_ &&
                    !video_sample_written_.load(std::memory_order_acquire)) {
                    if (mp4_writer_->WriteVideoNv12(
                            black_video_frame_.data(), config_.video_width,
                            0, 10'000'000U / config_.video_frame_rate,
                            &detail) != recorder::mp4::Error::Ok) {
                        MarkVideoFailure("Writing the final privacy-safe MP4 black frame failed.");
                    } else {
                        video_sample_written_.store(true, std::memory_order_release);
                    }
                }
                if (video_target_was_enabled_.load(std::memory_order_acquire)) {
                    if (!video_failed_ &&
                        video_sample_written_.load(std::memory_order_acquire) &&
                        mp4_writer_->Finalize(&detail) == recorder::mp4::Error::Ok) {
                        video_finalized = true;
                    } else {
                        mp4_writer_->Abort();
                        MarkVideoFailure(
                            "Finalizing selected-window MP4 failed; audio recovery was retained.");
                    }
                }
                mp4_writer_.reset();
            }
        }

        if (!audio_finalized && !video_finalized) {
            std::lock_guard<std::mutex> lock(mutex_);
            FailLocked(RECORDER_NATIVE_IO_ERROR,
                       "Neither fragmented recording writer could finalize.");
        }
    }

    mutable std::mutex mutex_;
    std::condition_variable cv_;
    std::condition_variable video_cv_;
    std::condition_variable ready_cv_;
    MixedCaptureSessionConfig config_;
    Source render_;
    Source microphone_;
    recorder::timeline::CanonicalTimeline timeline_;
    std::uint64_t session_generation_ = 0;
    recorder::timeline::SessionDurationClock duration_clock_;
    std::uint64_t next_output_frame_ = 0;
    std::thread mixer_;
    std::thread video_;
    std::shared_ptr<recorder::video::WgcWindowCaptureSession> video_capture_;
    recorder::video::DynamicVideoRoute video_route_;
    std::mutex video_transition_mutex_;
    std::vector<std::uint8_t> black_video_frame_;
    std::unique_ptr<recorder::mp4::Writer> mp4_writer_;
    std::mutex mp4_mutex_;
    std::atomic<std::uint64_t> audio_end_100ns_{0};
    std::atomic<bool> video_failed_{false};
    std::atomic<bool> video_sample_written_{false};
    std::atomic<bool> video_target_was_enabled_{false};
    std::string video_error_;
    std::string video_target_error_;
    RecorderNativeStats stats_{};
    RecorderNativeResult failure_ = RECORDER_NATIVE_OK;
    std::string error_;
    bool started_ = false;
    bool stop_requested_ = false;
    bool writer_ready_ = false;
    bool paused_ = false;
    bool microphone_muted_ = false;
    RecorderNativeMicrophonePcmCallback microphone_pcm_callback_ = nullptr;
    void* microphone_pcm_context_ = nullptr;
};

MixedCaptureSession::MixedCaptureSession()
    : impl_(std::make_unique<Impl>()) {}

MixedCaptureSession::~MixedCaptureSession() = default;

RecorderNativeResult MixedCaptureSession::Start(MixedCaptureSessionConfig config) {
    return impl_->Start(std::move(config));
}

RecorderNativeResult MixedCaptureSession::Stop() {
    return impl_->Stop();
}

RecorderNativeResult MixedCaptureSession::SetRecordingPaused(bool paused) {
    return impl_->SetRecordingPaused(paused);
}

RecorderNativeResult MixedCaptureSession::SetMicrophoneMuted(bool muted) {
    return impl_->SetMicrophoneMuted(muted);
}

RecorderNativeResult MixedCaptureSession::SetMicrophonePcmCallback(
    RecorderNativeMicrophonePcmCallback callback,
    void* context) {
    return impl_->SetMicrophonePcmCallback(callback, context);
}

RecorderNativeResult MixedCaptureSession::SetVideoTarget(
    std::uintptr_t window_handle,
    std::uint32_t process_id,
    std::uint64_t process_creation_time_100ns) {
    return impl_->SetVideoTarget(
        window_handle, process_id, process_creation_time_100ns);
}

RecorderNativeResult MixedCaptureSession::DisableVideoTarget() {
    return impl_->DisableVideoTarget();
}

RecorderNativeResult MixedCaptureSession::health_result() const {
    return impl_->health_result();
}

RecorderNativeStats MixedCaptureSession::stats() const {
    return impl_->stats();
}

std::string MixedCaptureSession::last_error() const {
    return impl_->last_error();
}

}  // namespace recorder::bridge
