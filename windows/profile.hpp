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

// Initialize GPA before D3D12 device creation and destroy it before releasing
// the device. The caller owns the device across this entire call.
template <typename CreateDevice, typename WhileOpen>
void with_profile(GpaFunctionTable& api, bool probe, CreateDevice create_device,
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

    auto closed = api.GpaCloseContext(context);
    auto destroyed = api.GpaDestroy();
    check_gpa(closed, "GpaCloseContext");
    check_gpa(destroyed, "GpaDestroy");
}

} // namespace warm_reboot
