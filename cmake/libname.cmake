# Give a library target of the project being configured another file name,
# without patching its sources. Passed as CMAKE_PROJECT_<PROJECT>_INCLUDE, so it
# runs right after that project's project() call, together with
#   LIBNAME_TARGET  library target, e.g. libscip
#   LIBNAME_OUTPUT  base name, e.g. scipcpx: libscipcpx.dll / .lib on Windows
#                   (the "lib" prefix SCIP and GCG use with MSVC),
#                   libscipcpx.so.<ver> and libscipcpx.<ver>.dylib elsewhere.
# CMake derives the SONAME, macOS install name, symlinks and import library from
# OUTPUT_NAME, and the installed package configs refer to the unchanged target name,
# so dependent projects (GCG, drivers) link the renamed library through it.

# No cmake_minimum_required here: it would reset the including project's policies.
if(CMAKE_VERSION VERSION_LESS 3.19)
  message(FATAL_ERROR "libname.cmake needs CMake 3.19 (cmake_language DEFER)")
endif()
if(NOT LIBNAME_TARGET OR NOT LIBNAME_OUTPUT)
  message(FATAL_ERROR "libname.cmake needs LIBNAME_TARGET and LIBNAME_OUTPUT")
endif()

set(_libname_output "${LIBNAME_OUTPUT}")
if(MSVC)
  set(_libname_output "lib${LIBNAME_OUTPUT}")
endif()

# The target is only defined later, in a subdirectory: set the property once the
# top-level directory has been processed, before generation. EVAL fixes the
# values now (deferred arguments would be expanded only when the call runs).
cmake_language(EVAL CODE "
  cmake_language(DEFER DIRECTORY \"${CMAKE_SOURCE_DIR}\" CALL
    set_target_properties ${LIBNAME_TARGET} PROPERTIES OUTPUT_NAME ${_libname_output})")
