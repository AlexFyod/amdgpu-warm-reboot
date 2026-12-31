#pragma once

#include <stdexcept>
#include <string>

#include <gpu_performance_api/gpu_perf_api.h>

namespace warm_reboot {

inline void check_gpa(GpaStatus status, const char* operation)
{
    if (status != kGpaStatusOk) {
        throw std::runtime_error(std::string(operation) + " failed (GPUPerfAPI status " +
                                 std::to_string(static_cast<int>(status)) + ")");
    }
}

struct CleanupStatus
{
    GpaStatus closed;
    GpaStatus destroyed;
};

// Initialize GPA before D3D12 device creation and destroy it before releasing
// the device. Report cleanup separately because while_open can queue a reboot.
template <typename CreateDevice, typename WhileOpen>
[[nodiscard]] CleanupStatus with_profile(GpaFunctionTable& api, bool probe, CreateDevice create_device,
                                         WhileOpen while_open)
{
    check_gpa(api.GpaInitialize(kGpaInitializeDefaultBit), "GpaInitialize");
    GpaContextId context = nullptr;
    bool opened = false;
    try {
        auto mode = probe ? kGpaOpenContextClockModeNoneBit : kGpaOpenContextClockModePeakBit;
        check_gpa(api.GpaOpenContext(create_device(), mode, &context), "GpaOpenContext");
        opened = true;
        while_open();
    } catch (...) {
        if (opened) {
            api.GpaCloseContext(context);
        }
        api.GpaDestroy();
        throw;
    }

    return {api.GpaCloseContext(context), api.GpaDestroy()};
}

} // namespace warm_reboot
