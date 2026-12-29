Laterna uses libraries from the FFmpeg project (https://ffmpeg.org) under the LGPLv2.1.
ffmpeg-9.1.tar.xz is the unmodified FFmpeg 9.1 release, the exact source of FFmpeg.framework.
build.sh configures it with LIB_FLAGS (LGPL only: no --enable-gpl, no --enable-nonfree) and links
libavformat, libavcodec, libswresample and libavutil into the dynamic FFmpeg.framework the app embeds,
exporting the symbols in exports.txt. Build your own with build.sh and put it in place of
Laterna.app/Frameworks/FFmpeg.framework (Contents/Frameworks on a Mac), then sign the app again.
