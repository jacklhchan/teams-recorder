#include "speech_tracks.h"
#include <chrono>
#include <fstream>
#include <limits>
#include <memory>
#include <string>

int main() {
    const auto path = std::filesystem::temp_directory_path() /
        ("recorder-tracks-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::array<float, 1920> a{}, b{};
    a.fill(0.5f);
    b.fill(-2.0f);
    a[0] = std::numeric_limits<float>::quiet_NaN();
    {
        auto tracks = std::make_unique<recorder::bridge::SpeechTracks>(path);
        tracks->Push(a.data(), b.data());
        b.fill(0.0f);
        tracks->Push(a.data(), b.data());
    }
    {
        auto duplicate = std::make_unique<recorder::bridge::SpeechTracks>(path);
        duplicate->Push(b.data(), a.data());
    }
    std::array<std::int16_t, 3840> samples{};
    std::ifstream input(path, std::ios::binary);
    bool valid = input.read(reinterpret_cast<char*>(samples.data()), sizeof(samples)) &&
        input.peek() == EOF && samples[0] == 0 && samples[1] == -32767 &&
        samples[2] == 16383 && samples[1921] == 0 && samples.back() == 0;
    input.close();
    std::filesystem::remove(path);
    return valid ? 0 : 1;
}
