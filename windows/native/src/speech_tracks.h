#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <mutex>
#include <thread>

namespace recorder::bridge {
// Stereo 48 kHz signed PCM. Left is the selected output, right the gated mic.
// The disk writer never holds the queue lock during I/O. A slow or full disk
// leaves a contiguous prefix instead of silently stitching across missing time.
class SpeechTracks {
    using Block = std::array<std::int16_t, 1920>;
    std::array<Block, 100> blocks_{};
    std::mutex mutex_;
    std::condition_variable cv_;
    std::size_t read_ = 0, count_ = 0;
    bool done_ = false;
    std::thread worker_;
    std::FILE* file_ = nullptr;

    void Write() {
        for (;;) {
            Block block;
            {
                std::unique_lock<std::mutex> lock(mutex_);
                cv_.wait(lock, [this] { return done_ || count_; });
                if (!count_) return;
                block = blocks_[read_];
                read_ = (read_ + 1) % blocks_.size();
                --count_;
            }
            if (std::fwrite(block.data(), sizeof(block), 1, file_) != 1) {
                std::lock_guard<std::mutex> lock(mutex_);
                done_ = true;
                return;
            }
        }
    }
public:
    explicit SpeechTracks(const std::filesystem::path& path) {
#ifdef _WIN32
        if (_wfopen_s(&file_, path.c_str(), L"wbx") != 0) return;
#else
        file_ = std::fopen(path.c_str(), "wbx");
#endif
        if (!file_) return;
        try { worker_ = std::thread([this] { Write(); }); }
        catch (...) { std::fclose(file_); file_ = nullptr; }
    }

    void Push(const float* render, const float* mic) {
        if (!file_) return;
        std::lock_guard<std::mutex> lock(mutex_);
        if (done_) return;
        if (count_ == blocks_.size()) {
            done_ = true;
            cv_.notify_one();
            return;
        }
        auto& block = blocks_[(read_ + count_) % blocks_.size()];
        for (std::size_t i = 0; i < block.size(); i += 2) {
            auto mono = [i](const float* p) {
                const float sample = (p[i] + p[i+1]) * 0.5f;
                return static_cast<std::int16_t>(std::isfinite(sample)
                    ? std::clamp(sample, -1.0f, 1.0f) * 32767.0f : 0.0f);
            };
            block[i] = mono(render);
            block[i+1] = mono(mic);
        }
        ++count_;
        cv_.notify_one();
    }

    ~SpeechTracks() {
        if (worker_.joinable()) {
            { std::lock_guard<std::mutex> lock(mutex_); done_ = true; }
            cv_.notify_one();
            worker_.join();
        }
        if (file_) std::fclose(file_);
    }
};
}
