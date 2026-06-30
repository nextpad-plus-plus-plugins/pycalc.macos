cmake_minimum_required(VERSION 3.20)
project(pycalc VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes)
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

# NOTE: Python is NOT linked at build time. pycalc dlopens a Python 3
# framework/dylib at runtime (see src/PyEmbed.mm) so the plugin dylib stays
# cleanly universal (arm64;x86_64) no matter what arch the local Python is, and
# loads even when Python is absent (then it shows an install hint). Hence no
# find_package(Python3) / target_link_libraries(python) here.
add_library(pycalc SHARED
    src/pycalc.mm
    src/PyEmbed.mm)
target_include_directories(pycalc PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE})
target_link_libraries(pycalc PRIVATE "-framework Cocoa" "-framework Foundation" ${CMAKE_DL_LIBS})
target_compile_options(pycalc PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)

# The host loads each plugin as plugins/<Folder>/<Folder>.dylib. Our folder base
# name is "pycalc", so the dylib MUST be "pycalc.dylib" (project name already
# matches, but set OUTPUT_NAME explicitly to be safe).
set_target_properties(pycalc PROPERTIES PREFIX "" SUFFIX ".dylib" OUTPUT_NAME "pycalc")
target_link_options(pycalc PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# Install (real plugins dir).
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/pycalc")
install(TARGETS pycalc DESTINATION "${PLUGIN_INSTALL_DIR}")
