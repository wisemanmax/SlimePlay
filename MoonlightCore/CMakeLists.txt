# Builds moonlight-common-c (the GameStream protocol core shared by every Moonlight client) plus ENet, nanors
# and SlimePlay's C helpers as one static library for Apple platforms. Called from scripts/build-moonlight.sh.
# OpenSSL and Opus are linked from SlimeDeps.xcframework (shared with ChiakiCore), not bundled here.
cmake_minimum_required(VERSION 3.20)
project(MoonlightCore C)

set(ML "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/moonlight-common-c")
set(DEPS_PREFIX "" CACHE PATH "prefix produced by build-deps.sh (OpenSSL, Opus)")

set(CMAKE_C_STANDARD 11)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(BUILD_SHARED_LIBS OFF)
set(ENET_NO_INSTALL ON CACHE BOOL "" FORCE)
add_subdirectory("${ML}/enet" enet)

file(GLOB ML_SOURCES "${ML}/src/*.c")
add_library(moonlight STATIC ${ML_SOURCES}
	"${ML}/nanors/rs.c"
	"${ML}/nanors/deps/obl/oblas_common.c"
	"${ML}/nanors/deps/obl/oblas_lite.c"
	src/slime_crypto.c
	src/slime_http.c
	src/slime_glue.c)

target_include_directories(moonlight PRIVATE
	include
	"${ML}/src"
	"${ML}/enet/include"
	"${ML}/nanors"
	"${ML}/nanors/deps"
	"${ML}/nanors/deps/obl"
	"${DEPS_PREFIX}/include")
target_compile_definitions(moonlight PRIVATE HAS_SOCKLEN_T NDEBUG)
target_compile_options(moonlight PRIVATE -Wno-unused-parameter -Wno-deprecated-declarations)
