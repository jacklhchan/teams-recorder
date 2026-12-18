#pragma once
#include "dynamic_video_route.h"
#include <algorithm>
#include <array>
#include <chrono>
#include <cstring>
#include <mutex>

namespace recorder::video {

// One in-memory thumbnail of the last sample accepted by the MP4 writer.
// Never open a second capture or fall back to a desktop screenshot.
class VideoPreview {
    using Clock = std::chrono::steady_clock;
    std::mutex mutex_;
    ExactWindowIdentity identity_{};
    Clock::time_point updated_{};
    static constexpr unsigned width = 224, height = 126;
    std::array<unsigned char, width * height * 4> pixels_{};

    static unsigned char channel(int value) noexcept {
        return static_cast<unsigned char>(std::clamp((value + 128) >> 8, 0, 255));
    }

public:
    void Clear() {
        std::lock_guard lock(mutex_);
        if (identity_.IsUsable()) pixels_.fill(0);
        identity_ = {};
    }

    void Publish(ExactWindowIdentity id, const unsigned char* nv12,
                 unsigned stride, unsigned w, unsigned h) {
        if (!id.IsUsable() || !nv12 || stride < w || w < 2 || h < 2 || w % 2 || h % 2)
            return Clear();
        const auto now = Clock::now();
        std::unique_lock lock(mutex_, std::try_to_lock);
        if (!lock || (id == identity_ && now - updated_ < std::chrono::milliseconds(400))) return;
        const auto* uv = nv12 + static_cast<size_t>(stride) * h;
        for (unsigned y = 0; y < height; ++y) {
            const auto sy = y * h / height;
            for (unsigned x = 0; x < width; ++x) {
                const auto sx = x * w / width;
                const auto index = (sy / 2) * stride + (sx & ~1U);
                const int l = 298 * (nv12[sy * stride + sx] - 16);
                const int u = uv[index] - 128, v = uv[index + 1] - 128;
                auto* p = pixels_.data() + (y * width + x) * 4;
                p[0] = channel(l + 541 * u);
                p[1] = channel(l - 55 * u - 136 * v);
                p[2] = channel(l + 459 * v);
                p[3] = 255;
            }
        }
        identity_ = id;
        updated_ = now;
    }

    bool Copy(ExactWindowIdentity id, unsigned char* dst, unsigned size) {
        std::lock_guard lock(mutex_);
        if (!dst || size != pixels_.size() || !id.IsUsable() || !(id == identity_) ||
            Clock::now() - updated_ > std::chrono::milliseconds(1500)) return false;
        std::memcpy(dst, pixels_.data(), pixels_.size());
        return true;
    }
};
} // namespace recorder::video
