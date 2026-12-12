# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(nlpa2 LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "nlpa2")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# MSVC 14.51 turns transitive use of <experimental/coroutine> into a hard
# static assertion. Some Windows plugins still include it, so suppress that
# deprecation until those dependencies move to the C++20 <coroutine> header.
add_compile_definitions(_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd"4100")
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)

# Windows VoWiFi audio + OpenCORE AMR-NB helper library.
set(OPENCORE_AMR_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../mobilecore/third_party/opencore-amr")
set(OPENCORE_AMRNB_ROOT "${OPENCORE_AMR_ROOT}/opencore/codecs_v2/audio/gsm_amr/amr_nb")
add_library(opencore_amrnb STATIC
  "${OPENCORE_AMR_ROOT}/amrnb/wrapper.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/agc.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/amrdecode.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/a_refl.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/b_cn_cod.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/bgnscd.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/c_g_aver.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d1035pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d2_11pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d2_9pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d3_14pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d4_17pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d8_31pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/dec_amr.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/dec_gain.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/dec_input_format_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/dec_lag3.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/dec_lag6.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d_gain_c.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d_gain_p.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d_plsf_3.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d_plsf_5.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/d_plsf.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/dtx_dec.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/ec_gains.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/ex_ctrl.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/if2_to_ets.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/int_lsf.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/lsp_avg.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/ph_disp.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/post_pro.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/preemph.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/pstfilt.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/qgain475_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/sp_dec.cpp"
  "${OPENCORE_AMRNB_ROOT}/dec/src/wmf_to_ets.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/amrencode.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/autocorr.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/c1035pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/c2_11pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/c2_9pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/c3_14pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/c4_17pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/c8_31pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/calc_cor.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/calc_en.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/cbsearch.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/cl_ltp.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/cod_amr.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/convolve.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/cor_h.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/cor_h_x2.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/cor_h_x.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/corrwght_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/div_32.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/dtx_enc.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/enc_lag3.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/enc_lag6.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/enc_output_format_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/ets_to_if2.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/ets_to_wmf.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/g_adapt.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/gain_q.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/g_code.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/g_pitch.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/hp_max.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/inter_36.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/inter_36_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/l_abs.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/lag_wind.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/lag_wind_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/l_comp.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/levinson.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/l_extract.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/lflg_upd.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/l_negate.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/lpc.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/ol_ltp.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/pitch_fr.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/pitch_ol.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/p_ol_wgh.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/pre_big.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/pre_proc.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/prm2bits.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/qgain475.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/qgain795.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/q_gain_c.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/q_gain_p.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/qua_gain.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/s10_8pf.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/set_sign.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/sid_sync.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/sp_enc.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/spreproc.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/spstproc.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/ton_stab.cpp"
  "${OPENCORE_AMRNB_ROOT}/enc/src/vad1.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/add.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/az_lsp.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/bitno_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/bitreorder_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/c2_9pf_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/div_s.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/extract_h.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/extract_l.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/gains_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/gc_pred.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/get_const_tbls.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/gmed_n.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/gray_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/grid_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/int_lpc.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/inv_sqrt.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/inv_sqrt_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/l_deposit_h.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/l_deposit_l.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/log2.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/log2_norm.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/log2_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/lsfwt.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/l_shr_r.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/lsp_az.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/lsp.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/lsp_lsf.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/lsp_lsf_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/lsp_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/mult_r.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/negate.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/norm_l.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/norm_s.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/overflow_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/ph_disp_tab.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/pow2.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/pow2_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/pred_lt.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/q_plsf_3.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/q_plsf_3_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/q_plsf_5.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/q_plsf_5_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/q_plsf.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/qua_gain_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/reorder.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/residu.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/round.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/set_zero.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/shr.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/shr_r.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/sqrt_l.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/sqrt_l_tbl.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/sub.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/syn_filt.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/weight_a.cpp"
  "${OPENCORE_AMRNB_ROOT}/common/src/window_tab.cpp"
)
target_include_directories(opencore_amrnb PRIVATE
  "${OPENCORE_AMR_ROOT}/oscl"
  "${OPENCORE_AMRNB_ROOT}/dec/src"
  "${OPENCORE_AMRNB_ROOT}/common/include"
  "${OPENCORE_AMRNB_ROOT}/dec/include"
  "${OPENCORE_AMR_ROOT}/opencore/codecs_v2/audio/gsm_amr/common/dec/include"
  "${OPENCORE_AMRNB_ROOT}/enc/src"
)
target_compile_definitions(opencore_amrnb PRIVATE _CRT_SECURE_NO_WARNINGS)
if(MSVC)
  target_compile_options(opencore_amrnb PRIVATE /W0 /EHsc)
endif()

add_library(vowifi_win_audio SHARED
  "vowifi_audio/vowifi_win_audio.cpp"
)
apply_standard_settings(vowifi_win_audio)
target_include_directories(vowifi_win_audio PRIVATE "${OPENCORE_AMR_ROOT}/amrnb")
target_compile_definitions(vowifi_win_audio PRIVATE WIN32_LEAN_AND_MEAN NOMINMAX)
target_link_libraries(vowifi_win_audio PRIVATE opencore_amrnb winmm advapi32 ole32)


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(TARGETS vowifi_win_audio RUNTIME DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)
