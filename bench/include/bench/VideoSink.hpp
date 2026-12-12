#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdio>

namespace trybench {

//! Кадры в FIFO, который читает ffmpeg.
//!
//! Запись — не часть замера и не имеет права добавлять кучу файлов: кадр уходит как есть
//! (BGRA8), кодирование делает ffmpeg, на диске промежуточных файлов не остаётся. Файл
//! открывается лениво, на первом кадре замера: ffmpeg уже ждёт на другом конце, а
//! прогревочные кадры в клип не попадают.
class VideoSink {
public:
    VideoSink() = default;
    ~VideoSink();

    VideoSink(const VideoSink&) = delete;
    VideoSink& operator=(const VideoSink&) = delete;

    void Open(const char* path);
    void Write(const void* data, size_t bytes);
    void Close();

    [[nodiscard]] bool IsOpen() const {
        return file_ != nullptr;
    }

    //! Кадры, которые реально дошли до ffmpeg: по счётчику bench.sh проверяет, что клип не пуст.
    [[nodiscard]] uint64_t FrameCount() const {
        return frames_;
    }

private:
    std::FILE* file_ = nullptr;
    uint64_t frames_ = 0;
};

}  // namespace trybench
