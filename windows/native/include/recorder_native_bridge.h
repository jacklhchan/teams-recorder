#pragma once

/*
 * Stable C ABI for the Teams Recorder native media bridge.
 * This header is C and C++ compatible; do not expose C++ types across it.
 */

#include <stdint.h>

#if defined(_WIN32)
  #if defined(RECORDER_NATIVE_BRIDGE_BUILDING)
    #define RECORDER_NATIVE_API __declspec(dllexport)
  #else
    #define RECORDER_NATIVE_API __declspec(dllimport)
  #endif
#else
  #define RECORDER_NATIVE_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RecorderNativeBridge RecorderNativeBridge;
typedef struct RecorderNativeEndpointList RecorderNativeEndpointList;

/*
 * Realtime microphone-only PCM tap used by the optional virtual microphone
 * publisher. Samples are interleaved float32 stereo at 48 kHz and remain
 * valid only for the duration of the callback. Implementations must copy or
 * enqueue without blocking the native mixer thread.
 */
typedef void (*RecorderNativeMicrophonePcmCallback)(
    const float* interleaved_stereo,
    uint32_t frame_count,
    uint32_t sample_rate,
    void* context);

typedef enum RecorderNativeResult {
    RECORDER_NATIVE_OK = 0,
    RECORDER_NATIVE_INVALID_ARGUMENT = 1,
    RECORDER_NATIVE_INVALID_STATE = 2,
    RECORDER_NATIVE_NOT_IMPLEMENTED = 3,
    RECORDER_NATIVE_INTERNAL_ERROR = 4,
    RECORDER_NATIVE_IO_ERROR = 5,
    RECORDER_NATIVE_CAPTURE_ERROR = 6,
    RECORDER_NATIVE_UNSUPPORTED_FORMAT = 7
} RecorderNativeResult;

typedef enum RecorderNativeState {
    RECORDER_NATIVE_STATE_READY = 0,
    RECORDER_NATIVE_STATE_RECORDING = 1,
    RECORDER_NATIVE_STATE_STOPPED = 2,
    RECORDER_NATIVE_STATE_FAULTED = 3,
    RECORDER_NATIVE_STATE_STARTING = 4,
    RECORDER_NATIVE_STATE_STOPPING = 5
} RecorderNativeState;

/* Read-only projection of one exact Teams microphone-button UIA control. */
typedef enum RecorderNativeTeamsMuteButtonState {
    RECORDER_NATIVE_TEAMS_MUTE_BUTTON_NOT_FOUND = 0,
    RECORDER_NATIVE_TEAMS_MUTE_BUTTON_MUTED = 1,
    RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNMUTED = 2,
    RECORDER_NATIVE_TEAMS_MUTE_BUTTON_UNAVAILABLE = 3
} RecorderNativeTeamsMuteButtonState;

typedef enum RecorderNativeCaptureMode {
    RECORDER_NATIVE_CAPTURE_SYSTEM_LOOPBACK = 0,
    RECORDER_NATIVE_CAPTURE_MICROPHONE = 1,
    RECORDER_NATIVE_CAPTURE_PROCESS_LOOPBACK = 2,
    /* System render loopback, optionally mixed with one exact capture endpoint. */
    RECORDER_NATIVE_CAPTURE_MIXED = 3,
    /* Mixed recording rooted at an explicitly selected process tree. */
    RECORDER_NATIVE_CAPTURE_SELECTED_APP_MIXED = 4,
    /* Exact HWND WGC video plus mixed AAC audio, published as MP4. */
    RECORDER_NATIVE_CAPTURE_SELECTED_WINDOW_AV = 5
} RecorderNativeCaptureMode;

/* Root audio source for recorder_native_start_selected_audio. */
typedef enum RecorderNativeSelectedAudioSource {
    /* System render loopback; no PID or process tree is involved. */
    RECORDER_NATIVE_SELECTED_AUDIO_SYSTEM_LOOPBACK = 0,
    /* Root PID plus every process in that root process's tree. */
    RECORDER_NATIVE_SELECTED_AUDIO_PROCESS_TREE_LOOPBACK = 1
} RecorderNativeSelectedAudioSource;

/*
 * Endpoint flow and default-role values deliberately use fixed-width macros
 * rather than a public enum/bitfield struct. This keeps the endpoint-list ABI
 * additive without imposing packing or lifetime rules on callers.
 */
#define RECORDER_NATIVE_ENDPOINT_FLOW_RENDER 0u
#define RECORDER_NATIVE_ENDPOINT_FLOW_CAPTURE 1u

#define RECORDER_NATIVE_ENDPOINT_DEFAULT_CONSOLE (1u << 0)
#define RECORDER_NATIVE_ENDPOINT_DEFAULT_MULTIMEDIA (1u << 1)
#define RECORDER_NATIVE_ENDPOINT_DEFAULT_COMMUNICATIONS (1u << 2)

typedef struct RecorderNativeStartOptions {
    /* Set to sizeof(RecorderNativeStartOptions) for ABI versioning. */
    uint32_t struct_size;
    RecorderNativeCaptureMode mode;
    /* Required UTF-8 final WAV path. The bridge copies it during this call. */
    const char* output_path_utf8;
    /* Optional UTF-8 WASAPI endpoint ID. NULL/empty selects the default. */
    const char* endpoint_id_utf8;
    /* Required only for RECORDER_NATIVE_CAPTURE_PROCESS_LOOPBACK. */
    uint32_t target_process_id;
    uint32_t reserved;
} RecorderNativeStartOptions;

/* Additive mixed-capture ABI. All strings are UTF-8 and copied on start. */
typedef struct RecorderNativeMixedStartOptions {
    uint32_t struct_size;
    /* Preferred exact managed-owned recording.audio-safety.partial.mp4 work
       path. Finalize closes it in place. Legacy final .m4a paths remain
       accepted and retain the sibling .partial + rename behaviour. */
    const char* output_path_utf8;
    /* NULL/empty selects the default render endpoint for system loopback. */
    const char* render_endpoint_id_utf8;
    /* NULL/empty disables microphone capture; a non-empty ID is selected exactly. */
    const char* microphone_endpoint_id_utf8;
    /* AAC target bitrate in bits/sec (64,000 through 320,000). */
    uint32_t aac_bitrate_bps;
    uint32_t reserved;
} RecorderNativeMixedStartOptions;

/*
 * Additive selected-audio mixed-capture ABI. All UTF-8 strings are copied on
 * start. output_path_utf8 should be the exact managed-owned
 * recording.audio-safety.partial.mp4 work path (legacy final .m4a paths are
 * accepted for ABI compatibility). NULL/empty
 * microphone_endpoint_id_utf8 means that no microphone is recorded; it never
 * selects a default microphone.
 *
 * SYSTEM_LOOPBACK optionally accepts render_endpoint_id_utf8 (NULL/empty is
 * the default render endpoint), and requires target_process_id == 0 and
 * included_process_tree == 0. PROCESS_TREE_LOOPBACK captures exactly the
 * non-zero root PID and its complete process tree; it requires
 * included_process_tree == 1 and render_endpoint_id_utf8 NULL/empty. Invalid
 * combinations are rejected and never fall back to system audio.
 * expected_process_creation_time_100ns is a UTC FILETIME value. It is zero
 * for SYSTEM_LOOPBACK and required for PROCESS_TREE_LOOPBACK, where native
 * code verifies it after opening the process before activation.
 */
typedef struct RecorderNativeSelectedAudioStartOptions {
    uint32_t struct_size;
    RecorderNativeSelectedAudioSource audio_source;
    const char* output_path_utf8;
    const char* render_endpoint_id_utf8;
    const char* microphone_endpoint_id_utf8;
    uint32_t target_process_id;
    uint32_t included_process_tree;
    /* Required AAC target bitrate in bits/sec (64,000 through 320,000). */
    uint32_t aac_bitrate_bps;
    uint32_t reserved;
    uint64_t expected_process_creation_time_100ns;
} RecorderNativeSelectedAudioStartOptions;

/*
 * Exact-window A/V recording. Both output paths are required and copied
 * before this call returns: audio_output_path_utf8 should be the exact
 * recording.audio-safety.partial.mp4 safety work file; video_output_path_utf8
 * is the exact recording.partial.mp4 A/V work file. Both are durably closed in
 * place; the managed session store owns publication to recording.mp4. Legacy
 * final .m4a safety paths remain accepted for ABI compatibility.
 *
 * target_window_handle, target_window_process_id, and
 * target_window_process_creation_time_100ns are an indivisible selected
 * Teams window identity. They can all be zero at start to create an
 * audio-first MP4 with privacy-black video frames. Native code verifies a
 * non-zero identity and uses GraphicsCaptureItem::CreateForWindow only; it
 * never falls back to desktop, monitor, title matching, or another HWND.
 */
typedef struct RecorderNativeSelectedWindowAvStartOptions {
    uint32_t struct_size;
    RecorderNativeSelectedAudioSource audio_source;
    const char* audio_output_path_utf8;
    const char* video_output_path_utf8;
    const char* render_endpoint_id_utf8;
    const char* microphone_endpoint_id_utf8;
    uint64_t target_window_handle;
    uint32_t target_window_process_id;
    uint32_t audio_target_process_id;
    uint32_t included_process_tree;
    uint32_t video_width;
    uint32_t video_height;
    uint32_t video_frame_rate;
    uint32_t video_bitrate_bps;
    uint32_t aac_bitrate_bps;
    uint32_t reserved;
    uint64_t audio_process_creation_time_100ns;
    uint64_t target_window_process_creation_time_100ns;
} RecorderNativeSelectedWindowAvStartOptions;

/*
 * An exact window identity used to replace or enable video while a
 * selected-window A/V session is recording. The bridge copies this value
 * before returning. All three identity fields are required; a zero or partial
 * identity is rejected. The native session serializes transitions and fences
 * callbacks by an internal monotonically increasing generation, so a late
 * frame from a replaced/closed window is never muxed after the transition.
 */
typedef struct RecorderNativeVideoTargetOptions {
    uint32_t struct_size;
    uint32_t reserved;
    uint64_t target_window_handle;
    uint32_t target_window_process_id;
    uint32_t reserved2;
    uint64_t target_window_process_creation_time_100ns;
} RecorderNativeVideoTargetOptions;

typedef struct RecorderNativeStats {
    /* Set to sizeof(RecorderNativeStats) before calling get_stats. */
    uint32_t struct_size;
    RecorderNativeCaptureMode mode;
    uint32_t source_sample_rate;
    uint32_t source_channels;
    uint32_t output_sample_rate;
    uint32_t output_channels;
    uint32_t event_driven;
    uint32_t reserved;
    uint64_t packets;
    uint64_t input_frames;
    uint64_t output_frames;
    uint64_t silent_packets;
    uint64_t discontinuities;
    uint64_t first_qpc_100ns;
    uint64_t last_qpc_100ns;
    float peak;
    /* Additive v2 canonical-timeline diagnostics. Older callers may provide
       the v1 96-byte prefix by setting struct_size accordingly. */
    uint64_t render_drift_corrections;
    uint64_t render_late_packets;
    uint64_t render_late_frames_dropped;
    uint64_t render_queue_overflows;
    uint64_t render_source_disconnects;
    uint64_t render_discontinuities;
    uint64_t microphone_drift_corrections;
    uint64_t microphone_late_packets;
    uint64_t microphone_late_frames_dropped;
    uint64_t microphone_queue_overflows;
    uint64_t microphone_source_disconnects;
    uint64_t microphone_discontinuities;
    /* Additive v3 live per-source level envelopes, normalized to 0..1.
       These are instantaneous post-normalization values for UI metering,
       not a replacement for the session-wide peak above. */
    float primary_level_peak;
    float primary_level_rms;
    float microphone_level_peak;
    float microphone_level_rms;
    /* Additive v4 crash-recovery checkpoints. A non-zero sequence means the
       named prefix was acknowledged by the sink marker, IMFByteStream::Flush,
       and FlushFileBuffers. Audio and A/V advance independently. */
    uint64_t audio_durable_checkpoint_sequence;
    uint64_t audio_durable_checkpoint_bytes;
    uint64_t audio_durable_checkpoint_100ns;
    uint64_t video_durable_checkpoint_sequence;
    uint64_t video_durable_checkpoint_bytes;
    uint64_t video_durable_checkpoint_100ns;
    /* Additive v5 exact-window evidence. This counts only WGC frames that
       passed the current HWND/PID/creation-time fence and were successfully
       written to the MP4. Privacy-black continuity frames never increment it. */
    uint64_t captured_window_frames;
} RecorderNativeStats;

#define RECORDER_NATIVE_STATS_V1_SIZE 96u
#define RECORDER_NATIVE_STATS_V2_SIZE 192u
#define RECORDER_NATIVE_STATS_V3_SIZE 208u
#define RECORDER_NATIVE_STATS_V4_SIZE 256u
#define RECORDER_NATIVE_STATS_V5_SIZE 264u

RECORDER_NATIVE_API RecorderNativeBridge* recorder_native_create(void);

/*
 * Releases a bridge handle. The caller must externally synchronize this call:
 * call it only after it has ensured that no API call on this same handle is
 * executing or can begin. The bridge serializes its internal state operations,
 * but does not provide concurrent handle-lifetime safety with destruction.
 * After this function returns, `bridge` is permanently invalid and must not be
 * passed to any bridge API (including diagnostic or query functions).
 */
RECORDER_NATIVE_API void recorder_native_destroy(RecorderNativeBridge* bridge);

/*
 * Legacy entry point retained for ABI compatibility. It returns
 * RECORDER_NATIVE_INVALID_ARGUMENT because an output path is required.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_start(RecorderNativeBridge* bridge);

/*
 * Starts one capture source and returns after it is running. All pointer fields
 * are copied before return. No source silently falls back to another mode.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_start_with_options(
    RecorderNativeBridge* bridge,
    const RecorderNativeStartOptions* options);

RECORDER_NATIVE_API RecorderNativeResult recorder_native_start_mixed(
    RecorderNativeBridge* bridge,
    const RecorderNativeMixedStartOptions* options);

/*
 * Starts mixed M4A capture with an explicit system or selected-process-tree
 * root source. Validation completes before session creation. Unsupported or
 * malformed combinations return RECORDER_NATIVE_INVALID_ARGUMENT; no source
 * substitution or fallback is performed.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_start_selected_audio(
    RecorderNativeBridge* bridge,
    const RecorderNativeSelectedAudioStartOptions* options);

RECORDER_NATIVE_API RecorderNativeResult recorder_native_start_selected_window_av(
    RecorderNativeBridge* bridge,
    const RecorderNativeSelectedWindowAvStartOptions* options);

/*
 * Enables or replaces the exact HWND WGC target of an already-recording A/V
 * session. A failed WGC admission leaves audio and the MP4 timeline running
 * with black frames; it never substitutes a desktop, monitor, or other
 * window. Valid only for RECORDER_NATIVE_CAPTURE_SELECTED_WINDOW_AV.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_set_video_target(
    RecorderNativeBridge* bridge,
    const RecorderNativeVideoTargetOptions* options);

/*
 * Disables the current exact HWND target of an already-recording A/V session.
 * Audio continues and the MP4 retains its fixed canvas with black frames.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_disable_video_target(
    RecorderNativeBridge* bridge);

/*
 * Fail-closed native decode validation for a finalized H.264/AAC MP4. The
 * function opens both streams and obtains at least one decoded video and
 * audio sample. It does not retain frame or audio bytes. This intentionally
 * has no bridge-handle argument because startup recovery runs after a former
 * capture handle may already have been released.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_validate_h264_aac_mp4(
    const char* path_utf8);

/*
 * Fail-closed native decode validation for a finalized AAC-only ISO-BMFF
 * fallback. Accepts legacy .m4a and v0.9 audio-safety .mp4 paths.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_validate_aac_m4a(
    const char* path_utf8);

/* Optional split channels for future mixed sessions, off by default. */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_set_split_tracks(
    RecorderNativeBridge* bridge, uint32_t enabled);

/* Holds exact media time with silence and privacy-black video until resumed. */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_set_recording_paused(
    RecorderNativeBridge* bridge, uint32_t paused);

/*
 * Sets the microphone contribution to a mixed M4A capture to an absolute
 * state. `muted` must be 0 or 1; this is intentionally not a toggle. The
 * call is valid only while a mixed capture with a microphone is recording.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_set_microphone_muted(
    RecorderNativeBridge* bridge,
    uint32_t muted);

/*
 * Installs or clears the microphone-only PCM tap. A NULL callback clears the
 * tap and requires a NULL context. The callback is never invoked after
 * recorder_native_destroy returns.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_set_microphone_pcm_callback(
    RecorderNativeBridge* bridge,
    RecorderNativeMicrophonePcmCallback callback,
    void* context);

/* Stops capture, drains the source, flushes 48 kHz stereo output, and finalizes once. */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_stop(RecorderNativeBridge* bridge);
RECORDER_NATIVE_API RecorderNativeState recorder_native_get_state(const RecorderNativeBridge* bridge);
/* The bridge accepts the v1 96-byte prefix and copies no more than the
   caller-provided struct_size. */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_get_stats(
    const RecorderNativeBridge* bridge,
    RecorderNativeStats* stats);

/*
 * Produces an immutable snapshot of active WASAPI render and capture endpoints.
 * The snapshot owns all returned UTF-8 strings and is independent of the
 * bridge after this call. On failure, *out_list is NULL and the bridge's
 * last-error diagnostic is updated. Do not call this concurrently with another
 * operation on the same bridge when the diagnostic matters.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_enumerate_endpoints(
    RecorderNativeBridge* bridge,
    RecorderNativeEndpointList** out_list);

/*
 * Returns the active render endpoints that currently contain an audio session
 * owned by Teams.exe (classic Teams) or ms-teams.exe (new Teams). The returned
 * list uses the normal endpoint-list accessors and is an in-memory preflight
 * hint only: an empty list is successful and means unknown/no active Teams
 * render session. This probe never starts capture and never changes the
 * selected endpoint or falls back to a different capture source.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_probe_teams_render_endpoints(
    RecorderNativeBridge* bridge,
    RecorderNativeEndpointList** out_list);

/*
 * Reads only AutomationId=microphone-button under one already-admitted Teams
 * top-level HWND. It never invokes UIA and never changes Teams state. The
 * current action Name is interpreted natively and is not returned to callers.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_read_teams_mute_button_state(
    uint64_t window_handle,
    uint32_t* out_state);

/* Manual mute button only. Never invoke an Unmute action. Verify separately. */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_request_teams_mute(
    uint64_t window_handle, uint32_t pid, uint64_t creation_time);

/* Releases an endpoint snapshot. NULL is accepted. */
RECORDER_NATIVE_API void recorder_native_endpoint_list_destroy(
    RecorderNativeEndpointList* list);

/* Returns the number of snapshot entries. */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_endpoint_list_get_count(
    const RecorderNativeEndpointList* list,
    uint32_t* out_count);

/*
 * Reads one snapshot entry. On success the returned strings are non-NULL,
 * NUL-terminated, immutable, and valid only until list_destroy(list). Callers
 * must copy them before releasing the list and must never free them directly.
 */
RECORDER_NATIVE_API RecorderNativeResult recorder_native_endpoint_list_get(
    const RecorderNativeEndpointList* list,
    uint32_t index,
    uint32_t* out_flow,
    uint32_t* out_default_flags,
    const char** out_endpoint_id_utf8,
    const char** out_friendly_name_utf8);

/*
 * For a non-NULL handle, the pointer is bridge-owned and remains valid until the
 * next API call on that handle or its destruction. The NULL-handle diagnostic is
 * implementation-owned and must not be freed by the caller.
 */
RECORDER_NATIVE_API const char* recorder_native_get_last_error(const RecorderNativeBridge* bridge);

/* Version of this ABI implementation, not the host application's version. */
RECORDER_NATIVE_API const char* recorder_native_version(void);

#ifdef __cplusplus
}
#endif
