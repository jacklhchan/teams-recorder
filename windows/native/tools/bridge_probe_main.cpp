#include "recorder_native_bridge.h"

#include <windows.h>

#include <charconv>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <string>
#include <string_view>

namespace {

void PrintUsage() {
    std::cerr
        << "Usage:\n"
        << "  Recorder.BridgeProbe.exe window <hwnd> <pid> <seconds> <new-output.mp4>\n"
        << "  Recorder.BridgeProbe.exe system <seconds> <output.wav> [endpoint-id]\n"
        << "  Recorder.BridgeProbe.exe mic <seconds> <output.wav> [endpoint-id]\n"
        << "  Recorder.BridgeProbe.exe process <pid> <seconds> <output.wav>\n"
        << "  Recorder.BridgeProbe.exe mixed <seconds> <output.m4a> [render-endpoint-id|-] [microphone-endpoint-id|-]\n"
        << "  Recorder.BridgeProbe.exe selected <pid> <seconds> <output.m4a> [microphone-endpoint-id|-]\n";
}

bool ParsePositiveU32(std::string_view text, std::uint32_t* value) {
    if (value == nullptr || text.empty()) {
        return false;
    }
    std::uint32_t parsed = 0;
    const char* const first = text.data();
    const char* const last = first + text.size();
    const auto result = std::from_chars(first, last, parsed, 10);
    if (result.ec != std::errc{} || result.ptr != last || parsed == 0) {
        return false;
    }
    *value = parsed;
    return true;
}

bool ReadProcessCreationTime100ns(std::uint32_t process_id, std::uint64_t* value) {
    if (value == nullptr) return false;
    const HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, process_id);
    if (process == nullptr) return false;
    FILETIME creation{};
    FILETIME exit{};
    FILETIME kernel{};
    FILETIME user{};
    const BOOL result = GetProcessTimes(process, &creation, &exit, &kernel, &user);
    CloseHandle(process);
    if (!result) return false;
    ULARGE_INTEGER timestamp{};
    timestamp.LowPart = creation.dwLowDateTime;
    timestamp.HighPart = creation.dwHighDateTime;
    *value = timestamp.QuadPart;
    return *value != 0;
}

const char* ResultName(RecorderNativeResult result) {
    switch (result) {
    case RECORDER_NATIVE_OK: return "OK";
    case RECORDER_NATIVE_INVALID_ARGUMENT: return "INVALID_ARGUMENT";
    case RECORDER_NATIVE_INVALID_STATE: return "INVALID_STATE";
    case RECORDER_NATIVE_NOT_IMPLEMENTED: return "NOT_IMPLEMENTED";
    case RECORDER_NATIVE_INTERNAL_ERROR: return "INTERNAL_ERROR";
    case RECORDER_NATIVE_IO_ERROR: return "IO_ERROR";
    case RECORDER_NATIVE_CAPTURE_ERROR: return "CAPTURE_ERROR";
    case RECORDER_NATIVE_UNSUPPORTED_FORMAT: return "UNSUPPORTED_FORMAT";
    }
    return "UNKNOWN";
}

void PrintFailure(RecorderNativeBridge* bridge, const char* operation,
                  RecorderNativeResult result) {
    std::cerr << operation << " failed: " << ResultName(result)
              << " (" << static_cast<int>(result) << ")";
    const char* const diagnostic = recorder_native_get_last_error(bridge);
    if (diagnostic != nullptr && diagnostic[0] != '\0') {
        std::cerr << ": " << diagnostic;
    }
    std::cerr << "\n";
}

void PrintStats(const RecorderNativeStats& stats) {
    std::cout
        << "stats mode=" << static_cast<int>(stats.mode)
        << " sourceRate=" << stats.source_sample_rate
        << " sourceChannels=" << stats.source_channels
        << " outputRate=" << stats.output_sample_rate
        << " outputChannels=" << stats.output_channels
        << " eventDriven=" << stats.event_driven
        << " packets=" << stats.packets
        << " inputFrames=" << stats.input_frames
        << " outputFrames=" << stats.output_frames
        << " silentPackets=" << stats.silent_packets
        << " discontinuities=" << stats.discontinuities
        << " firstQpc100ns=" << stats.first_qpc_100ns
        << " lastQpc100ns=" << stats.last_qpc_100ns
        << " peak=" << stats.peak
        << "\n";
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 4) {
        PrintUsage();
        return 64;
    }

    const std::string mode_text(argv[1]);
    RecorderNativeStartOptions options{};
    options.struct_size = sizeof(options);
    RecorderNativeMixedStartOptions mixed_options{};
    mixed_options.struct_size = sizeof(mixed_options);
    RecorderNativeSelectedAudioStartOptions selected_options{};
    selected_options.struct_size = sizeof(selected_options);
    std::uint32_t seconds = 0;

    if (mode_text == "window") {
        RecorderNativeSelectedWindowAvStartOptions av{};
        av.struct_size = sizeof(av);
        std::uint32_t hwnd = 0;
        if (argc != 6 || !ParsePositiveU32(argv[2], &hwnd) ||
            !ParsePositiveU32(argv[3], &av.target_window_process_id) ||
            !ParsePositiveU32(argv[4], &seconds) || seconds > 60 ||
            !ReadProcessCreationTime100ns(av.target_window_process_id,
                                         &av.target_window_process_creation_time_100ns)) {
            PrintUsage();
            return 64;
        }
        const std::string safety = std::string(argv[5]) + ".audio-safety.partial.mp4";
        av.audio_output_path_utf8 = safety.c_str();
        av.video_output_path_utf8 = argv[5];
        av.target_window_handle = hwnd;
        av.audio_source = RECORDER_NATIVE_SELECTED_AUDIO_SYSTEM_LOOPBACK;
        av.video_width = 1280;
        av.video_height = 720;
        av.video_frame_rate = 15;
        av.video_bitrate_bps = 2000000;
        av.aac_bitrate_bps = 128000;
        auto* bridge = recorder_native_create();
        if (!bridge) return 1;
        auto result = recorder_native_start_selected_window_av(bridge, &av);
        if (result == RECORDER_NATIVE_OK) {
            Sleep(seconds * 1000U);
            const auto start = GetTickCount64();
            result = recorder_native_stop(bridge);
            std::cout << "stop_ms=" << GetTickCount64() - start << "\n";
        }
        if (result != RECORDER_NATIVE_OK) PrintFailure(bridge, "window", result);
        RecorderNativeStats stats{};
        stats.struct_size = sizeof(stats);
        recorder_native_get_stats(bridge, &stats);
        std::cout << "captured_window_frames=" << stats.captured_window_frames << "\n";
        recorder_native_destroy(bridge);
        if (result != RECORDER_NATIVE_OK) return 1;
        const auto start = GetTickCount64();
        result = recorder_native_validate_h264_aac_mp4(av.video_output_path_utf8);
        std::cout << "validation_ms=" << GetTickCount64() - start << " result=" << result << "\n";
        return result == RECORDER_NATIVE_OK && stats.captured_window_frames > 0 ? 0 : 1;
    }
    if (mode_text == "system" || mode_text == "mic") {
        if (argc != 4 && argc != 5) {
            PrintUsage();
            return 64;
        }
        if (!ParsePositiveU32(argv[2], &seconds) || seconds > 86'400U) {
            std::cerr << "seconds must be a decimal value from 1 to 86400\n";
            return 64;
        }
        options.mode = mode_text == "system"
            ? RECORDER_NATIVE_CAPTURE_SYSTEM_LOOPBACK
            : RECORDER_NATIVE_CAPTURE_MICROPHONE;
        options.output_path_utf8 = argv[3];
        options.endpoint_id_utf8 = argc == 5 ? argv[4] : nullptr;
    } else if (mode_text == "process") {
        if (argc != 5 || !ParsePositiveU32(argv[2], &options.target_process_id) ||
            !ParsePositiveU32(argv[3], &seconds) || seconds > 86'400U) {
            PrintUsage();
            return 64;
        }
        options.mode = RECORDER_NATIVE_CAPTURE_PROCESS_LOOPBACK;
        options.output_path_utf8 = argv[4];
    } else if (mode_text == "mixed") {
        if (argc < 4 || argc > 6 ||
            !ParsePositiveU32(argv[2], &seconds) || seconds > 86'400U) {
            PrintUsage();
            return 64;
        }
        mixed_options.output_path_utf8 = argv[3];
        mixed_options.aac_bitrate_bps = 128000U;
        mixed_options.render_endpoint_id_utf8 =
            argc >= 5 && std::string_view(argv[4]) != "-" ? argv[4] : nullptr;
        mixed_options.microphone_endpoint_id_utf8 =
            argc >= 6 && std::string_view(argv[5]) != "-" ? argv[5] : nullptr;
    } else if (mode_text == "selected") {
        if ((argc != 5 && argc != 6) ||
            !ParsePositiveU32(argv[2], &selected_options.target_process_id) ||
            !ParsePositiveU32(argv[3], &seconds) || seconds > 86'400U ||
            !ReadProcessCreationTime100ns(
                selected_options.target_process_id,
                &selected_options.expected_process_creation_time_100ns)) {
            PrintUsage();
            return 64;
        }
        selected_options.audio_source = RECORDER_NATIVE_SELECTED_AUDIO_PROCESS_TREE_LOOPBACK;
        selected_options.output_path_utf8 = argv[4];
        selected_options.microphone_endpoint_id_utf8 =
            argc == 6 && std::string_view(argv[5]) != "-" ? argv[5] : nullptr;
        selected_options.included_process_tree = 1U;
        selected_options.aac_bitrate_bps = 128000U;
    } else {
        PrintUsage();
        return 64;
    }

    RecorderNativeBridge* const bridge = recorder_native_create();
    if (bridge == nullptr) {
        std::cerr << "recorder_native_create failed\n";
        return 1;
    }

    int exit_code = 0;
    RecorderNativeResult result = mode_text == "mixed"
        ? recorder_native_start_mixed(bridge, &mixed_options)
        : mode_text == "selected"
            ? recorder_native_start_selected_audio(bridge, &selected_options)
            : recorder_native_start_with_options(bridge, &options);
    if (result != RECORDER_NATIVE_OK) {
        PrintFailure(bridge, "start", result);
        exit_code = 1;
    } else {
        std::cout << "recording mode=" << mode_text << " seconds=" << seconds
                  << " output=" << (mode_text == "mixed"
                      ? mixed_options.output_path_utf8
                      : mode_text == "selected"
                          ? selected_options.output_path_utf8
                          : options.output_path_utf8) << "\n";
        Sleep(seconds * 1000U);
        result = recorder_native_stop(bridge);
        if (result != RECORDER_NATIVE_OK) {
            PrintFailure(bridge, "stop", result);
            exit_code = 1;
        }
    }

    RecorderNativeStats stats{};
    stats.struct_size = sizeof(stats);
    result = recorder_native_get_stats(bridge, &stats);
    if (result != RECORDER_NATIVE_OK) {
        PrintFailure(bridge, "get_stats", result);
        exit_code = 1;
    } else {
        PrintStats(stats);
    }
    recorder_native_destroy(bridge);
    return exit_code;
}
