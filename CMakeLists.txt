cmake_minimum_required(VERSION 3.20)
project(discord_net C)

if(APPLE AND NOT OPENSSL_ROOT_DIR)
    foreach(cand /opt/homebrew/opt/openssl /opt/homebrew/opt/openssl@3 /usr/local/opt/openssl)
        if(EXISTS "${cand}/include/openssl/ssl.h")
            set(OPENSSL_ROOT_DIR "${cand}")
            break()
        endif()
    endforeach()
endif()

find_package(OpenSSL REQUIRED)
find_package(CURL REQUIRED)
find_package(ZLIB REQUIRED)
find_package(Threads REQUIRED)

add_library(discord_net_impl STATIC csrc/discord_net.c)
target_include_directories(discord_net_impl PUBLIC csrc)
target_link_libraries(discord_net_impl PUBLIC OpenSSL::SSL OpenSSL::Crypto CURL::libcurl ZLIB::ZLIB Threads::Threads)
set_target_properties(discord_net_impl PROPERTIES C_STANDARD 11 POSITION_INDEPENDENT_CODE ON)

add_library(discord_net INTERFACE)
target_link_libraries(discord_net INTERFACE discord_net_impl)
