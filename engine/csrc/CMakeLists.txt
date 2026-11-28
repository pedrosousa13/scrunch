# Builds jpegli's encoder from the pinned libjxl submodule, with Highway, plus the C shim
# around it. Only the encoder sources; nothing else of libjxl is configured or built.
# build.rs runs this with the cmake crate.
cmake_minimum_required(VERSION 3.16)
project(scrunch_jpegli C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/lib)

set(THIRD_PARTY ${CMAKE_CURRENT_SOURCE_DIR}/../third_party)
set(JXL ${THIRD_PARTY}/libjxl)

# Highway, the SIMD library jpegli uses: the library only.
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(HWY_ENABLE_TESTS OFF CACHE BOOL "" FORCE)
set(HWY_ENABLE_EXAMPLES OFF CACHE BOOL "" FORCE)
set(HWY_ENABLE_CONTRIB OFF CACHE BOOL "" FORCE)
set(HWY_ENABLE_INSTALL OFF CACHE BOOL "" FORCE)
add_subdirectory(${THIRD_PARTY}/highway highway EXCLUDE_FROM_ALL)

# jpegli implements the libjpeg 8 API on libjpeg-turbo's headers, configured as libjxl does.
set(JPEG_LIB_VERSION 80)
set(BITS_IN_JSAMPLE 8)
set(MEM_SRCDST_SUPPORTED 1)
configure_file(${THIRD_PARTY}/libjpeg-turbo/jconfig.h.in include/jpegli/jconfig.h)
configure_file(${THIRD_PARTY}/libjpeg-turbo/jpeglib.h include/jpegli/jpeglib.h COPYONLY)
configure_file(${THIRD_PARTY}/libjpeg-turbo/jmorecfg.h include/jpegli/jmorecfg.h COPYONLY)

# The encoder half of JPEGXL_INTERNAL_JPEGLI_SOURCES in lib/jxl_lists.cmake.
set(JPEGLI_ENCODER_SOURCES
  adaptive_quantization.cc
  bit_writer.cc
  bitstream.cc
  color_transform.cc
  common.cc
  destination_manager.cc
  downsample.cc
  encode.cc
  encode_finish.cc
  encode_streaming.cc
  entropy_coding.cc
  error.cc
  huffman.cc
  input.cc
  memory_manager.cc
  quant.cc
  simd.cc
)
list(TRANSFORM JPEGLI_ENCODER_SOURCES PREPEND ${JXL}/lib/jpegli/)

# One library: the shim and the jpegli encoder. No C++ exceptions, so errors only ever take the
# shim's setjmp/longjmp path.
add_library(scrunch_jpegli STATIC jpegli_shim.c ${JPEGLI_ENCODER_SOURCES})
target_include_directories(scrunch_jpegli PRIVATE
  ${JXL}
  ${JXL}/lib/include
  ${CMAKE_CURRENT_SOURCE_DIR}
  ${CMAKE_CURRENT_BINARY_DIR}/include/jpegli
)
target_compile_options(scrunch_jpegli PRIVATE
  $<$<COMPILE_LANGUAGE:CXX>:-fno-exceptions -fno-rtti>
  -fvisibility=hidden
)
target_link_libraries(scrunch_jpegli PRIVATE hwy)
