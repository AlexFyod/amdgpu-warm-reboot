// Win32 service and command-line entry points for the GPUPerfAPI workaround.
// The service waits for shutdown before opening a D3D12 device.
#include <windows.h>
#include <d3d12.h>
#include <dxgi1_2.h>
#include <reason.h>
#include <winsvc.h>
#include <wrl/client.h>

#include <atomic>
#include <cwchar>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <vector>

#include "profile.hpp"

namespace
{

using Microsoft::WRL::ComPtr;
using Module = std::unique_ptr<std::remove_pointer_t<HMODULE>, decltype(&FreeLibrary)>;
using Handle = std::unique_ptr<void, decltype(&CloseHandle)>;

wchar_t service_name[] = L"AmdGpuWarmReboot";
constexpr wchar_t parameters[] = L"SYSTEM\\CurrentControlSet\\Services\\AmdGpuWarmReboot\\Parameters";
constexpr DWORD profile_ms = 1000;

[[noreturn]] void fail(const char *operation, DWORD code = GetLastError())
{
    throw std::runtime_error(std::string(operation) + " failed (Windows error " + std::to_string(code) + ")");
}

void check_hr(HRESULT result, const char *operation)
{
    if (FAILED(result))
    {
        fail(operation, static_cast<DWORD>(result));
    }
}

struct Adapter
{
    std::wstring id;
    std::wstring name;
    ComPtr<IDXGIAdapter1> handle;
};

std::vector<Adapter> adapters()
{
    ComPtr<IDXGIFactory1> factory;
    check_hr(CreateDXGIFactory1(IID_PPV_ARGS(&factory)), "CreateDXGIFactory1");
    std::vector<Adapter> result;
    for (UINT index = 0;; ++index)
    {
        ComPtr<IDXGIAdapter1> adapter;
        HRESULT hr = factory->EnumAdapters1(index, &adapter);
        if (hr == DXGI_ERROR_NOT_FOUND)
        {
            break;
        }
        check_hr(hr, "EnumAdapters1");
        DXGI_ADAPTER_DESC1 desc{};
        check_hr(adapter->GetDesc1(&desc), "GetDesc1");
        if (desc.VendorId != 0x1002 || (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE))
        {
            continue;
        }

        // The installer persists this hardware ID because DXGI enumeration
        // order and adapter LUIDs can change across boots.
        wchar_t id[64];
        swprintf_s(id, L"%04X-%04X-%08X-%02X", desc.VendorId, desc.DeviceId, desc.SubSysId, desc.Revision);
        result.push_back({id, desc.Description, adapter});
    }
    return result;
}

Adapter select_adapter(const std::wstring &id)
{
    Adapter selected;
    for (const auto &candidate : adapters())
    {
        if (candidate.id == id)
        {
            if (selected.handle)
            {
                throw std::runtime_error("Multiple AMD adapters have the same hardware ID. "
                                         "Refusing to choose by enumeration order.");
            }
            selected = candidate;
        }
    }
    if (!selected.handle)
    {
        throw std::runtime_error("Selected AMD adapter is unavailable. Reinstall to select another GPU.");
    }
    return selected;
}

struct Config
{
    std::wstring id;
    bool cross_os;
};

Config read_config()
{
    // The installer writes these values under the SCM service key.
    wchar_t id[64]{};
    DWORD size = sizeof(id);
    LSTATUS error = RegGetValueW(HKEY_LOCAL_MACHINE, parameters, L"AdapterId", RRF_RT_REG_SZ, nullptr, id, &size);
    if (error != ERROR_SUCCESS)
    {
        fail("Read configured adapter", error);
    }
    DWORD mode = 0;
    size = sizeof(mode);
    error = RegGetValueW(HKEY_LOCAL_MACHINE, parameters, L"CrossOS", RRF_RT_REG_DWORD, nullptr, &mode, &size);
    if (error != ERROR_SUCCESS)
    {
        fail("Read configured mode", error);
    }
    if (mode > 1 || !id[0])
    {
        throw std::runtime_error("Invalid service settings. Run the installer again.");
    }
    return {id, mode == 1};
}

void enable_restart()
{
    HANDLE raw = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &raw))
    {
        fail("OpenProcessToken");
    }
    Handle token(raw, CloseHandle);
    TOKEN_PRIVILEGES privileges{};
    privileges.PrivilegeCount = 1;
    privileges.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
    if (!LookupPrivilegeValueW(nullptr, SE_SHUTDOWN_NAME, &privileges.Privileges[0].Luid))
    {
        fail("LookupPrivilegeValue");
    }
    // AdjustTokenPrivileges can return success when the token lacks the privilege.
    if (!AdjustTokenPrivileges(token.get(), FALSE, &privileges, 0, nullptr, nullptr) || GetLastError() != ERROR_SUCCESS)
    {
        fail("Enable shutdown privilege");
    }
}

enum class Action
{
    check,
    prepare,
    reboot
};

void run_profile(const std::wstring &id, Action action)
{
    auto adapter = select_adapter(id);
    // Resolve the SDK DLL beside the executable or in System32.
    Module dll(LoadLibraryExW(L"GPUPerfAPIDX12-x64.dll", nullptr,
                              LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32),
               FreeLibrary);
    if (!dll)
    {
        fail("Load GPUPerfAPIDX12-x64.dll");
    }
    auto get_table = reinterpret_cast<GpaGetFuncTablePtrType>(GetProcAddress(dll.get(), "GpaGetFuncTable"));
    if (!get_table)
    {
        fail("Find GpaGetFuncTable");
    }
    GpaFunctionTable api{};
    warm_reboot::check_gpa(get_table(&api), "GpaGetFuncTable");

    // Keep the device alive until with_profile closes the context and destroys
    // GPUPerfAPI. The driver can restore its clock policy at context close.
    ComPtr<ID3D12Device> device;
    const auto cleanup = warm_reboot::with_profile(
        api, action == Action::check,
        [&] {
            check_hr(D3D12CreateDevice(adapter.handle.Get(), D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device)),
                     "D3D12CreateDevice");
            return device.Get();
        },
        [&] {
            if (action != Action::check)
            {
                Sleep(profile_ms);
            }
            check_hr(device->GetDeviceRemovedReason(), "D3D12 device");
            if (action == Action::reboot)
            {
                // Queue an orderly restart while the context is still open. Apps
                // can veto it. The service makes its own request at shutdown.
                if (!ExitWindowsEx(EWX_REBOOT,
                                   SHTDN_REASON_FLAG_PLANNED | SHTDN_REASON_MAJOR_OTHER | SHTDN_REASON_MINOR_OTHER))
                {
                    fail("ExitWindowsEx");
                }
                std::cout << "Windows accepted the restart request.\n";
            }
        });

    // ExitWindowsEx succeeded if a reboot reached this point. A cleanup error
    // cannot cancel the request, so callers should not retry it.
    if (action == Action::reboot && (cleanup.closed != kGpaStatusOk || cleanup.destroyed != kGpaStatusOk))
    {
        std::cerr << "Warning: Windows already accepted the restart. GPUPerfAPI cleanup failed "
                  << "(GpaCloseContext " << static_cast<int>(cleanup.closed) << ", GpaDestroy "
                  << static_cast<int>(cleanup.destroyed) << ").\n";
        return;
    }
    warm_reboot::check_gpa(cleanup.closed, "GpaCloseContext");
    warm_reboot::check_gpa(cleanup.destroyed, "GpaDestroy");
}

void log_event(WORD type, const std::string &message)
{
    // Late shutdown logging is best effort because Event Log can stop first.
    HANDLE source = RegisterEventSourceW(nullptr, service_name);
    if (source)
    {
        const char *line = message.c_str();
        ReportEventA(source, type, 0, 1, nullptr, 1, 0, &line, nullptr);
        DeregisterEventSource(source);
    }
}

SERVICE_STATUS_HANDLE status_handle;
HANDLE stop_event;
std::atomic<DWORD> stop_control{0};

void report_state(DWORD state, DWORD controls = 0, DWORD error = NO_ERROR)
{
    SERVICE_STATUS status{};
    status.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
    status.dwCurrentState = state;
    status.dwControlsAccepted = controls;
    status.dwWin32ExitCode = error;
    if (state == SERVICE_START_PENDING || state == SERVICE_STOP_PENDING)
    {
        status.dwCheckPoint = 1;
        status.dwWaitHint = 4000;
    }
    SetServiceStatus(status_handle, &status);
}

DWORD WINAPI on_control(DWORD control, DWORD, void *, void *)
{
    if (control == SERVICE_CONTROL_INTERROGATE)
    {
        return NO_ERROR;
    }
    if (control != SERVICE_CONTROL_STOP && control != SERVICE_CONTROL_PRESHUTDOWN &&
        control != SERVICE_CONTROL_SHUTDOWN)
    {
        return ERROR_CALL_NOT_IMPLEMENTED;
    }
    // Record the first control and let ServiceMain make any driver calls.
    DWORD expected = 0;
    if (stop_control.compare_exchange_strong(expected, control))
    {
        report_state(SERVICE_STOP_PENDING);
        SetEvent(stop_event);
    }
    return NO_ERROR;
}

void WINAPI service_main(DWORD, wchar_t **)
{
    status_handle = RegisterServiceCtrlHandlerExW(service_name, on_control, nullptr);
    if (!status_handle)
    {
        return;
    }
    report_state(SERVICE_START_PENDING);
    DWORD result = NO_ERROR;
    try
    {
        Config config = read_config();
        Handle event(CreateEventW(nullptr, TRUE, FALSE, nullptr), CloseHandle);
        if (!event)
        {
            fail("CreateEvent");
        }
        stop_event = event.get();
        // Preshutdown blocks the next phase until this service has stopped.
        // Opt into the later notification instead when minimizing that gap.
        DWORD trigger = config.cross_os ? SERVICE_ACCEPT_SHUTDOWN : SERVICE_ACCEPT_PRESHUTDOWN;
        report_state(SERVICE_RUNNING, SERVICE_ACCEPT_STOP | trigger);
        if (WaitForSingleObject(event.get(), INFINITE) != WAIT_OBJECT_0)
        {
            fail("WaitForSingleObject");
        }
        // Installer updates and manual service stops skip GPU preparation.
        if (stop_control.load() != SERVICE_CONTROL_STOP)
        {
            run_profile(config.id, Action::prepare);
            log_event(EVENTLOG_INFORMATION_TYPE, "Requested peak clocks on " +
                                                     std::string(config.id.begin(), config.id.end()) +
                                                     (config.cross_os ? " at shutdown." : " at preshutdown."));
        }
    }
    catch (const std::exception &e)
    {
        log_event(EVENTLOG_ERROR_TYPE, e.what());
        result = ERROR_GEN_FAILURE;
    }
    report_state(SERVICE_STOPPED, 0, result);
}

int run(int argc, wchar_t **argv)
{
    const std::wstring command = argc > 1 ? argv[1] : L"";
    if (argc == 2 && command == L"--service")
    {
        SERVICE_TABLE_ENTRYW services[] = {{service_name, service_main}, {nullptr, nullptr}};
        if (!StartServiceCtrlDispatcherW(services))
        {
            fail("StartServiceCtrlDispatcher");
        }
    }
    else if (argc == 2 && command == L"--list")
    {
        // The installer parses the tab-separated ID and description.
        for (const auto &adapter : adapters())
        {
            std::wcout << adapter.id << L'\t' << adapter.name << L'\n';
        }
    }
    else if ((argc == 2 || argc == 3) && command == L"--check")
    {
        std::wstring id = argc == 3 ? std::wstring(argv[2]) : read_config().id;
        run_profile(id, Action::check);
        std::wcout << L"GPUPerfAPI opened " << id << L" without requesting clock changes.\n";
    }
    else if (argc == 2 && (command == L"--prepare" || command == L"--reboot"))
    {
        Config config = read_config();
        bool reboot = command == L"--reboot";
        if (reboot)
        {
            enable_restart();
        }
        run_profile(config.id, reboot ? Action::reboot : Action::prepare);
        if (!reboot)
        {
            std::cout << "Requested peak clocks for one second and closed the GPUPerfAPI context.\n";
        }
    }
    else
    {
        std::cout << "amdgpu-warm-reboot --list | --check [adapter-id] | --prepare | --reboot\n"
                     "Only --reboot requests an immediate Windows restart.\n";
        return argc == 2 && command == L"--help" ? 0 : 2;
    }
    return 0;
}

} // namespace

int wmain(int argc, wchar_t **argv)
{
    try
    {
        return run(argc, argv);
    }
    catch (const std::exception &e)
    {
        std::cerr << "amdgpu-warm-reboot: " << e.what() << '\n';
        return 1;
    }
}
