cmake_minimum_required(VERSION 3.15)
project(gpsfast CXX)
set(CMAKE_CXX_STANDARD 14)
# static CRT: the DLL must not need the Visual C++ redistributable on the player's PC
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded")

add_library(gpsfast SHARED gpsfast.cpp)
set_target_properties(gpsfast PROPERTIES PREFIX "")

enable_testing()
add_executable(gf_test test_gpsfast.cpp gpsfast.cpp)
add_test(NAME gf_test COMMAND gf_test)
