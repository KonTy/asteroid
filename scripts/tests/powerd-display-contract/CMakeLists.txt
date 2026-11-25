cmake_minimum_required(VERSION 3.16)
project(powerd-display-contract LANGUAGES CXX)

set(CMAKE_AUTOMOC ON)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

find_package(Qt5 COMPONENTS Core DBus Test REQUIRED)

if(NOT BOLIDE_SHELL_SOURCE)
    message(FATAL_ERROR "BOLIDE_SHELL_SOURCE is required")
endif()
if(NOT BOLIDE_POWERD_XML)
    message(FATAL_ERROR "BOLIDE_POWERD_XML is required")
endif()

add_executable(tst_real_powerd_display_contract
    tst_real_powerd_display_contract.cpp
    ${BOLIDE_SHELL_SOURCE}/powerddisplaytransport.cpp
    ${BOLIDE_SHELL_SOURCE}/powerddisplaytransport.h
    ${BOLIDE_SHELL_SOURCE}/powerdqnameddisplaytransport.cpp
    ${BOLIDE_SHELL_SOURCE}/powerdqnameddisplaytransport.h)

target_include_directories(tst_real_powerd_display_contract
    PRIVATE ${BOLIDE_SHELL_SOURCE})
target_link_libraries(tst_real_powerd_display_contract
    PRIVATE Qt5::Core Qt5::DBus Qt5::Test)

enable_testing()
add_test(NAME tst_real_powerd_display_contract
    COMMAND tst_real_powerd_display_contract)
set_tests_properties(tst_real_powerd_display_contract PROPERTIES
    ENVIRONMENT "BOLIDE_POWERD_XML=${BOLIDE_POWERD_XML}")
