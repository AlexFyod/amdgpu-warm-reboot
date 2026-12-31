// Small stand-ins for the Windows SDK and GPA. The Windows build tests use
// Microsoft's and AMD's actual headers instead.
#include <cassert>
#include <cwchar>
#include <sstream>
#include <string>
#include <vector>

using DWORD = unsigned;
using WORD = unsigned short;
using UINT = unsigned;
using HANDLE = void*;
using HMODULE = void*;
using HRESULT = int;
using LSTATUS = int;
using SERVICE_STATUS_HANDLE = void*;
#define WINAPI
#define IID_PPV_ARGS(x) (x)
#define FAILED(x) ((x) < 0)
#define swprintf_s(buffer, ...) std::swprintf(buffer, 64, __VA_ARGS__)

enum : DWORD {
    FALSE = 0, TRUE, NO_ERROR = 0, ERROR_SUCCESS = 0, WAIT_OBJECT_0 = 0,
    ERROR_GEN_FAILURE, ERROR_CALL_NOT_IMPLEMENTED, INFINITE,
    TOKEN_ADJUST_PRIVILEGES, TOKEN_QUERY, SE_PRIVILEGE_ENABLED, SE_SHUTDOWN_NAME,
    SHTDN_REASON_FLAG_PLANNED, SHTDN_REASON_MAJOR_OTHER, SHTDN_REASON_MINOR_OTHER,
    EWX_REBOOT, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ, RRF_RT_REG_DWORD,
    EVENTLOG_ERROR_TYPE, EVENTLOG_INFORMATION_TYPE,
    LOAD_LIBRARY_SEARCH_APPLICATION_DIR, LOAD_LIBRARY_SEARCH_SYSTEM32,
    SERVICE_WIN32_OWN_PROCESS, SERVICE_START_PENDING, SERVICE_RUNNING,
    SERVICE_STOP_PENDING, SERVICE_STOPPED, SERVICE_CONTROL_INTERROGATE,
    SERVICE_CONTROL_PRESHUTDOWN, SERVICE_CONTROL_SHUTDOWN, SERVICE_CONTROL_STOP,
    SERVICE_ACCEPT_STOP = 1, SERVICE_ACCEPT_PRESHUTDOWN = 2, SERVICE_ACCEPT_SHUTDOWN = 4,
    D3D_FEATURE_LEVEL_11_0, DXGI_ADAPTER_FLAG_SOFTWARE = 2
};
constexpr int DXGI_ERROR_NOT_FOUND = -1;
static std::string calls;
static char reject;
static bool step(char c) { calls += c; return c != reject; }
static DWORD cross_os, control, accepted, state, log_type;
static int handle;
static const wchar_t* gpu = L"1002-744C-12341043-C8";
static DWORD RegGetValueW(DWORD, const wchar_t*, const wchar_t*, DWORD type, void*, void* data, DWORD*)
{
    if (type == RRF_RT_REG_SZ) {
        std::wcscpy(static_cast<wchar_t*>(data), gpu);
    } else {
        *static_cast<DWORD*>(data) = cross_os;
    }
    return ERROR_SUCCESS;
}

namespace Microsoft::WRL {
template<class T> struct ComPtr {
    T* p = nullptr;
    T* operator->() const { return p; }
    T** operator&() { return &p; }
    T* Get() { return p; }
    explicit operator bool() const { return p != nullptr; }
};
}
struct DXGI_ADAPTER_DESC1 {
    UINT VendorId, DeviceId, SubSysId, Revision, Flags;
    const wchar_t* Description;
};
struct IDXGIAdapter1 {
    DXGI_ADAPTER_DESC1 desc;
    HRESULT GetDesc1(DXGI_ADAPTER_DESC1* out) { *out = desc; return 0; }
};
static std::vector<IDXGIAdapter1> cards{
    {{0x8086, 1, 0, 0, 0, L"Other"}},
    {{0x1002, 2, 0, 0, DXGI_ADAPTER_FLAG_SOFTWARE, L"Software"}},
    {{0x1002, 0x164E, 0, 0, 0, L"Integrated"}},
    {{0x1002, 0x744C, 0x12341043, 0xC8, 0, L"RX 7900 XTX"}}
};
struct IDXGIFactory1 {
    HRESULT EnumAdapters1(UINT index, IDXGIAdapter1** out) {
        if (index >= cards.size()) return DXGI_ERROR_NOT_FOUND;
        *out = &cards[index];
        return 0;
    }
} factory;
static HRESULT CreateDXGIFactory1(IDXGIFactory1** out) { *out = &factory; return 0; }
struct ID3D12Device {
    HRESULT GetDeviceRemovedReason() { return reject == 'R' ? -1 : 0; }
} device;
static HRESULT D3D12CreateDevice(IDXGIAdapter1* adapter, int, ID3D12Device** out)
{
    assert(adapter->desc.DeviceId == 0x744C);
    *out = &device;
    return step('D') ? 0 : -1;
}

using GpaStatus = int;
using GpaContextId = void*;
enum { kGpaStatusOk, kGpaInitializeDefaultBit, kGpaOpenContextClockModeNoneBit,
       kGpaOpenContextClockModePeakBit };
struct GpaFunctionTable {
    int GpaInitialize(int) { return !step('I'); }
    int GpaOpenContext(void* d, int mode, void** ctx) {
        assert(d == &device);
        *ctx = d;
        return !step(mode == kGpaOpenContextClockModePeakBit ? 'P' : 'N');
    }
    int GpaCloseContext(void* ctx) { assert(ctx == &device); return !step('C'); }
    int GpaDestroy() { return !step('X'); }
};
using GpaGetFuncTablePtrType = int (*)(void*);
static GpaGetFuncTablePtrType GetProcAddress(HMODULE, const char*) { return [](void*) { return 0; }; }
static HMODULE LoadLibraryExW(const wchar_t*, void*, DWORD) { return &handle; }
static void FreeLibrary(HMODULE) {}
static void Sleep(DWORD ms) { assert(ms == 1000); step('W'); }
static bool ExitWindowsEx(DWORD flags, DWORD) { assert(flags == EWX_REBOOT); return step('B'); }

struct TOKEN_PRIVILEGES { DWORD PrivilegeCount; struct { DWORD Attributes, Luid; } Privileges[1]; };
static HANDLE GetCurrentProcess() { return &handle; }
static DWORD GetLastError() { return 0; }
static bool OpenProcessToken(HANDLE, DWORD, HANDLE* out) { *out = &handle; return true; }
static bool AdjustTokenPrivileges(...) { return reject != 'T'; }
static bool LookupPrivilegeValueW(...) { return true; }
static void CloseHandle(HANDLE) {}
static HANDLE RegisterEventSourceW(...) { return &handle; }
static void ReportEventA(HANDLE, WORD type, ...) { log_type = type; }
static void DeregisterEventSource(HANDLE) {}
struct SERVICE_TABLE_ENTRYW { wchar_t* name; void (*main)(DWORD, wchar_t**); };
struct SERVICE_STATUS {
    DWORD dwServiceType, dwCurrentState, dwControlsAccepted, dwWin32ExitCode, dwCheckPoint, dwWaitHint;
};
static DWORD (*handler)(DWORD, DWORD, void*, void*);
static HANDLE RegisterServiceCtrlHandlerExW(const wchar_t*, decltype(handler) fn, void*)
{
    handler = fn;
    return &handle;
}
static bool StartServiceCtrlDispatcherW(SERVICE_TABLE_ENTRYW* table) { table->main(0, nullptr); return true; }
static void SetServiceStatus(HANDLE, SERVICE_STATUS* status)
{
    state = status->dwCurrentState;
    if (state == SERVICE_RUNNING) accepted = status->dwControlsAccepted;
}
static HANDLE CreateEventW(...) { return &handle; }
static void SetEvent(HANDLE) { assert(state == SERVICE_STOP_PENDING); }
static DWORD WaitForSingleObject(HANDLE, DWORD)
{
    assert(state == SERVICE_RUNNING);
    handler(control, 0, nullptr, nullptr);
    return WAIT_OBJECT_0;
}

#include "../windows/main.cpp"

static void command(std::wstring option, const std::string& expected, char failure = 0)
{
    wchar_t* argv[] = {nullptr, option.data()};
    calls.clear();
    reject = failure;
    const bool queued = option == L"--reboot" && (failure == 'C' || failure == 'X');
    std::ostringstream warning;
    auto* previous = queued ? std::cerr.rdbuf(warning.rdbuf()) : nullptr;
    int result = wmain(2, argv);
    if (queued) {
        std::cerr.rdbuf(previous);
        assert(warning.str().find("already accepted the restart") != std::string::npos);
    }
    assert(result == (failure && !queued && option != L"--service" ? 1 : 0));
    assert(calls == expected);
}

int main()
{
    assert(adapters().size() == 2);
    command(L"--check", "IDNCX");
    command(L"--check", "IDNCX", 'R');
    command(L"--prepare", "IDPWCX");
    command(L"--reboot", "IDPWBCX");
    command(L"--reboot", "", 'T');
    command(L"--reboot", "I", 'I');
    command(L"--reboot", "IDX", 'D');
    command(L"--reboot", "IDPX", 'P');
    command(L"--reboot", "IDPWCX", 'R');
    command(L"--reboot", "IDPWBCX", 'B');
    command(L"--reboot", "IDPWBCX", 'C');
    command(L"--reboot", "IDPWBCX", 'X');
    command(L"--prepare", "IDPWCX", 'C');
    command(L"--prepare", "IDPWCX", 'X');

    for (cross_os = 0; cross_os < 2; ++cross_os) {
        stop_control = 0;
        control = SERVICE_CONTROL_STOP;
        command(L"--service", "");
        assert(accepted == (SERVICE_ACCEPT_STOP |
               (cross_os ? SERVICE_ACCEPT_SHUTDOWN : SERVICE_ACCEPT_PRESHUTDOWN)));
        assert(state == SERVICE_STOPPED);
        control = cross_os ? SERVICE_CONTROL_SHUTDOWN : SERVICE_CONTROL_PRESHUTDOWN;
        stop_control = 0;
        command(L"--service", "IDPWCX");
        assert(state == SERVICE_STOPPED && log_type == EVENTLOG_INFORMATION_TYPE);
        stop_control = 0;
        command(L"--service", "IDPX", 'P');
        assert(state == SERVICE_STOPPED && log_type == EVENTLOG_ERROR_TYPE);
    }
    cross_os = 0;
    cards.push_back(cards.back());
    command(L"--reboot", "", 'A'); // Ambiguous.
    cards.resize(3);
    command(L"--reboot", "", 'A'); // Missing.
    std::wcout << L"Windows CLI and service tests passed\n";
}
