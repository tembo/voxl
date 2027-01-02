FROM rust:1.93-bookworm
RUN apt-get update -qq && apt-get install -y -qq mingw-w64 nasm cmake libclang-dev npm >/dev/null && npm i -g esbuild && rustup target add x86_64-pc-windows-gnu && update-alternatives --set x86_64-w64-mingw32-g++ /usr/bin/x86_64-w64-mingw32-g++-posix && update-alternatives --set x86_64-w64-mingw32-gcc /usr/bin/x86_64-w64-mingw32-gcc-posix
RUN git clone -q --depth 1 -b stable https://code.videolan.org/videolan/x264 /x264 && cd /x264 && ./configure --host=x86_64-w64-mingw32 --cross-prefix=x86_64-w64-mingw32- --enable-static --disable-cli --prefix=/w >/dev/null && make -j8 >/dev/null 2>&1 && make install >/dev/null
RUN printf 'set(CMAKE_SYSTEM_NAME Windows)\nset(CMAKE_SYSTEM_PROCESSOR x86_64)\nset(CMAKE_C_COMPILER x86_64-w64-mingw32-gcc)\nset(CMAKE_CXX_COMPILER x86_64-w64-mingw32-g++)\n' > /t.cmake
RUN git clone -q --depth 1 -b v1.5.2 https://github.com/xiph/opus /opus && cmake -S /opus -B /opus/b -DCMAKE_TOOLCHAIN_FILE=/t.cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/w -DOPUS_STACK_PROTECTOR=OFF -DOPUS_FORTIFY_SOURCE=OFF >/dev/null && cmake --build /opus/b -j8 -t install >/dev/null
RUN git clone -q --depth 1 https://chromium.googlesource.com/libyuv/libyuv /yuv && cmake -S /yuv -B /yuv/b -DCMAKE_TOOLCHAIN_FILE=/t.cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/w >/dev/null && cmake --build /yuv/b -j8 -t yuv >/dev/null && cp /yuv/b/libyuv.a /w/lib/ && cp -r /yuv/include/* /w/include/
# src is this repository, with windows_libs in build.rs linking the libraries in /w instead of vcpkg's
COPY src /s
WORKDIR /s
ENV CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER=x86_64-w64-mingw32-gcc BINDGEN_EXTRA_CLANG_ARGS="--target=x86_64-w64-mingw32 --sysroot=/usr/x86_64-w64-mingw32 -I/usr/x86_64-w64-mingw32/include"
