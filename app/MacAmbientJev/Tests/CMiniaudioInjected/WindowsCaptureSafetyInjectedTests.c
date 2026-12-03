#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef CINTERFACE
#define CINTERFACE
#endif
#ifndef COBJMACROS
#define COBJMACROS
#endif

#include <windows.h>
#include <objbase.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <endpointvolume.h>
#include <mmdeviceapi.h>
#include <tlhelp32.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int mja_test_interception_enabled;
static int mja_test_set_event_failure;
static DWORD mja_test_set_event_error;
static unsigned mja_test_set_event_calls;
static unsigned mja_test_wait_calls;
static unsigned mja_test_close_calls;
static unsigned mja_test_snapshot_calls;

static HANDLE WINAPI mja_test_CreateToolhelp32Snapshot(DWORD flags, DWORD process_id)
{
    mja_test_snapshot_calls++;
    return CreateToolhelp32Snapshot(flags, process_id);
}

static BOOL WINAPI mja_test_SetEvent(HANDLE event)
{
    if (!mja_test_interception_enabled) return SetEvent(event);
    mja_test_set_event_calls++;
    if (mja_test_set_event_failure) {
        SetLastError(mja_test_set_event_error);
        return FALSE;
    }
    return TRUE;
}

static DWORD WINAPI mja_test_WaitForSingleObject(HANDLE handle, DWORD milliseconds)
{
    if (!mja_test_interception_enabled) return WaitForSingleObject(handle, milliseconds);
    mja_test_wait_calls++;
    SetLastError(ERROR_INVALID_HANDLE);
    return WAIT_FAILED;
}

static BOOL WINAPI mja_test_CloseHandle(HANDLE handle)
{
    if (!mja_test_interception_enabled) return CloseHandle(handle);
    mja_test_close_calls++;
    SetLastError(ERROR_INVALID_HANDLE);
    return FALSE;
}

static HRESULT STDMETHODCALLTYPE mja_test_get_device(
    IMMDeviceEnumerator *self, LPCWSTR endpoint_id, IMMDevice **device);
static HRESULT STDMETHODCALLTYPE mja_test_get_device_state(IMMDevice *self, DWORD *state);
static HRESULT STDMETHODCALLTYPE mja_test_activate(
    IMMDevice *self, REFIID interface_id, DWORD class_context,
    PROPVARIANT *activation_parameters, void **interface_out);
static ULONG STDMETHODCALLTYPE mja_test_release_device(IMMDevice *self);
static HRESULT STDMETHODCALLTYPE mja_test_get_session_enumerator(
    IAudioSessionManager2 *self, IAudioSessionEnumerator **session_enumerator);
static HRESULT STDMETHODCALLTYPE mja_test_get_session_count(
    IAudioSessionEnumerator *self, int *session_count);
static ULONG STDMETHODCALLTYPE mja_test_release_session_enumerator(IAudioSessionEnumerator *self);
static ULONG STDMETHODCALLTYPE mja_test_release_session_manager(IAudioSessionManager2 *self);
static HRESULT STDMETHODCALLTYPE mja_test_get_session(
    IAudioSessionEnumerator *self, int index, IAudioSessionControl **control);
static HRESULT STDMETHODCALLTYPE mja_test_get_session_state(
    IAudioSessionControl *self, AudioSessionState *state);
static HRESULT STDMETHODCALLTYPE mja_test_session_query_interface(
    IAudioSessionControl *self, REFIID interface_id, void **interface_out);
static HRESULT STDMETHODCALLTYPE mja_test_get_process_id(IAudioSessionControl2 *self, DWORD *process_id);
static HRESULT STDMETHODCALLTYPE mja_test_get_peak(IAudioMeterInformation *self, float *peak);
static ULONG STDMETHODCALLTYPE mja_test_release_control(IAudioSessionControl *self);
static ULONG STDMETHODCALLTYPE mja_test_release_control2(IAudioSessionControl2 *self);
static ULONG STDMETHODCALLTYPE mja_test_release_meter(IAudioMeterInformation *self);

#undef SetEvent
#define SetEvent mja_test_SetEvent
#undef WaitForSingleObject
#define WaitForSingleObject mja_test_WaitForSingleObject
#undef CloseHandle
#define CloseHandle mja_test_CloseHandle
#undef IMMDeviceEnumerator_GetDevice
#define IMMDeviceEnumerator_GetDevice(self, endpoint_id, device) \
    mja_test_get_device((self), (endpoint_id), (device))
#undef IMMDevice_GetState
#define IMMDevice_GetState(self, state) mja_test_get_device_state((self), (state))
#undef IMMDevice_Activate
#define IMMDevice_Activate(self, interface_id, class_context, activation_parameters, interface_out) \
    mja_test_activate((self), (interface_id), (class_context), (activation_parameters), (interface_out))
#undef IMMDevice_Release
#define IMMDevice_Release(self) mja_test_release_device((self))
#undef IAudioSessionManager2_GetSessionEnumerator
#define IAudioSessionManager2_GetSessionEnumerator(self, session_enumerator) \
    mja_test_get_session_enumerator((self), (session_enumerator))
#undef IAudioSessionEnumerator_GetCount
#define IAudioSessionEnumerator_GetCount(self, session_count) \
    mja_test_get_session_count((self), (session_count))
#undef IAudioSessionEnumerator_Release
#define IAudioSessionEnumerator_Release(self) mja_test_release_session_enumerator((self))
#undef IAudioSessionManager2_Release
#define IAudioSessionManager2_Release(self) mja_test_release_session_manager((self))

#undef CreateToolhelp32Snapshot
#define CreateToolhelp32Snapshot mja_test_CreateToolhelp32Snapshot
#undef IAudioSessionEnumerator_GetSession
#define IAudioSessionEnumerator_GetSession(self, index, control) \
    mja_test_get_session((self), (index), (control))
#undef IAudioSessionControl_GetState
#define IAudioSessionControl_GetState(self, state) mja_test_get_session_state((self), (state))
#undef IAudioSessionControl_QueryInterface
#define IAudioSessionControl_QueryInterface(self, interface_id, interface_out) \
    mja_test_session_query_interface((self), (interface_id), (interface_out))
#undef IAudioSessionControl2_GetProcessId
#define IAudioSessionControl2_GetProcessId(self, process_id) mja_test_get_process_id((self), (process_id))
#undef IAudioMeterInformation_GetPeakValue
#define IAudioMeterInformation_GetPeakValue(self, peak) mja_test_get_peak((self), (peak))
#undef IAudioSessionControl_Release
#define IAudioSessionControl_Release(self) mja_test_release_control((self))
#undef IAudioSessionControl2_Release
#define IAudioSessionControl2_Release(self) mja_test_release_control2((self))
#undef IAudioMeterInformation_Release
#define IAudioMeterInformation_Release(self) mja_test_release_meter((self))

#include "../../Sources/CMiniaudio/WindowsCaptureSafety.c"

typedef struct mja_test_session {
    IAudioSessionControl control;
    IAudioSessionControl2 control2;
    IAudioMeterInformation meter;
    AudioSessionState state;
    DWORD process_id;
    float peak;
    unsigned acquired[3];
    unsigned released[3];
    unsigned peak_calls;
} mja_test_session;

static mja_test_session mja_test_sessions[3];
static int mja_test_session_count;
static HRESULT mja_test_meter_query_result;
static HRESULT mja_test_process_id_result;
static HRESULT mja_test_peak_result;

static mja_test_session *mja_test_find_session(void *self)
{
    unsigned index;
    for (index = 0; index < 3; index++) {
        mja_test_session *session = &mja_test_sessions[index];
        if (self == &session->control || self == &session->control2 || self == &session->meter) {
            return session;
        }
    }
    abort();
}

static HRESULT STDMETHODCALLTYPE mja_test_get_session(
    IAudioSessionEnumerator *self, int index, IAudioSessionControl **control)
{
    (void)self;
    if (index < 0 || index >= mja_test_session_count) return E_INVALIDARG;
    *control = &mja_test_sessions[index].control;
    mja_test_sessions[index].acquired[0]++;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE mja_test_get_session_state(
    IAudioSessionControl *self, AudioSessionState *state)
{
    *state = mja_test_find_session(self)->state;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE mja_test_session_query_interface(
    IAudioSessionControl *self, REFIID interface_id, void **interface_out)
{
    mja_test_session *session = mja_test_find_session(self);
    *interface_out = NULL;
    if (memcmp(interface_id, &MJA_IID_IAudioSessionControl2, sizeof(GUID)) == 0) {
        *interface_out = &session->control2;
        session->acquired[1]++;
        return S_OK;
    }
    if (memcmp(interface_id, &MJA_IID_IAudioMeterInformation, sizeof(GUID)) != 0) return E_NOINTERFACE;
    if (SUCCEEDED(mja_test_meter_query_result)) {
        *interface_out = &session->meter;
        session->acquired[2]++;
    }
    return mja_test_meter_query_result;
}

static HRESULT STDMETHODCALLTYPE mja_test_get_process_id(IAudioSessionControl2 *self, DWORD *process_id)
{
    if (SUCCEEDED(mja_test_process_id_result)) *process_id = mja_test_find_session(self)->process_id;
    return mja_test_process_id_result;
}

static HRESULT STDMETHODCALLTYPE mja_test_get_peak(IAudioMeterInformation *self, float *peak)
{
    mja_test_session *session = mja_test_find_session(self);
    session->peak_calls++;
    if (SUCCEEDED(mja_test_peak_result)) *peak = session->peak;
    return mja_test_peak_result;
}

static ULONG STDMETHODCALLTYPE mja_test_release_control(IAudioSessionControl *self)
{
    mja_test_find_session(self)->released[0]++;
    return 0;
}

static ULONG STDMETHODCALLTYPE mja_test_release_control2(IAudioSessionControl2 *self)
{
    mja_test_find_session(self)->released[1]++;
    return 0;
}

static ULONG STDMETHODCALLTYPE mja_test_release_meter(IAudioMeterInformation *self)
{
    mja_test_find_session(self)->released[2]++;
    return 0;
}

static int mja_test_device_enumerator_storage;
static int mja_test_device_storage;
static int mja_test_manager_storage;
static int mja_test_session_enumerator_storage;
static DWORD mja_test_device_state;
static HRESULT mja_test_get_state_result;
static HRESULT mja_test_activate_result;
static HRESULT mja_test_session_enumerator_result;
static unsigned mja_test_get_device_calls;
static unsigned mja_test_get_state_calls;
static unsigned mja_test_activate_calls;
static unsigned mja_test_device_release_calls;
static unsigned mja_test_get_session_enumerator_calls;
static unsigned mja_test_session_enumerator_release_calls;
static unsigned mja_test_manager_release_calls;

static IMMDeviceEnumerator *mja_test_device_enumerator(void)
{
    return (IMMDeviceEnumerator *)(void *)&mja_test_device_enumerator_storage;
}

static IMMDevice *mja_test_device(void)
{
    return (IMMDevice *)(void *)&mja_test_device_storage;
}

static IAudioSessionManager2 *mja_test_manager(void)
{
    return (IAudioSessionManager2 *)(void *)&mja_test_manager_storage;
}

static IAudioSessionEnumerator *mja_test_session_enumerator(void)
{
    return (IAudioSessionEnumerator *)(void *)&mja_test_session_enumerator_storage;
}

static HRESULT STDMETHODCALLTYPE mja_test_get_device(
    IMMDeviceEnumerator *self, LPCWSTR endpoint_id, IMMDevice **device)
{
    (void)self;
    (void)endpoint_id;
    mja_test_get_device_calls++;
    *device = mja_test_device();
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE mja_test_get_device_state(IMMDevice *self, DWORD *state)
{
    (void)self;
    mja_test_get_state_calls++;
    if (SUCCEEDED(mja_test_get_state_result)) *state = mja_test_device_state;
    return mja_test_get_state_result;
}

static HRESULT STDMETHODCALLTYPE mja_test_activate(
    IMMDevice *self, REFIID interface_id, DWORD class_context,
    PROPVARIANT *activation_parameters, void **interface_out)
{
    (void)self;
    (void)interface_id;
    (void)class_context;
    (void)activation_parameters;
    mja_test_activate_calls++;
    if (SUCCEEDED(mja_test_activate_result)) *interface_out = mja_test_manager();
    return mja_test_activate_result;
}

static ULONG STDMETHODCALLTYPE mja_test_release_device(IMMDevice *self)
{
    (void)self;
    mja_test_device_release_calls++;
    return 1;
}

static HRESULT STDMETHODCALLTYPE mja_test_get_session_enumerator(
    IAudioSessionManager2 *self, IAudioSessionEnumerator **session_enumerator)
{
    (void)self;
    mja_test_get_session_enumerator_calls++;
    if (SUCCEEDED(mja_test_session_enumerator_result)) {
        *session_enumerator = mja_test_session_enumerator();
    }
    return mja_test_session_enumerator_result;
}

static HRESULT STDMETHODCALLTYPE mja_test_get_session_count(
    IAudioSessionEnumerator *self, int *session_count)
{
    (void)self;
    *session_count = mja_test_session_count;
    return S_OK;
}

static ULONG STDMETHODCALLTYPE mja_test_release_session_enumerator(IAudioSessionEnumerator *self)
{
    (void)self;
    mja_test_session_enumerator_release_calls++;
    return 1;
}

static ULONG STDMETHODCALLTYPE mja_test_release_session_manager(IAudioSessionManager2 *self)
{
    (void)self;
    mja_test_manager_release_calls++;
    return 1;
}

static void mja_test_reset_fakes(void)
{
    unsigned index;
    memset(mja_test_sessions, 0, sizeof(mja_test_sessions));
    for (index = 0; index < 3; index++) mja_test_sessions[index].state = AudioSessionStateActive;
    mja_test_session_count = 0;
    mja_test_meter_query_result = S_OK;
    mja_test_process_id_result = S_OK;
    mja_test_peak_result = S_OK;
    mja_test_snapshot_calls = 0;
    mja_test_device_state = DEVICE_STATE_ACTIVE;
    mja_test_get_state_result = S_OK;
    mja_test_activate_result = S_OK;
    mja_test_session_enumerator_result = S_OK;
    mja_test_get_device_calls = 0;
    mja_test_get_state_calls = 0;
    mja_test_activate_calls = 0;
    mja_test_device_release_calls = 0;
    mja_test_get_session_enumerator_calls = 0;
    mja_test_session_enumerator_release_calls = 0;
    mja_test_manager_release_calls = 0;
}

static int mja_test_setup_environment(
    mja_capture_environment *environment, mja_environment_context *context)
{
    memset(environment, 0, sizeof(*environment));
    memset(context, 0, sizeof(*context));
    environment->endpoint_id = (WCHAR *)L"injected-endpoint";
    environment->loopback = 1;
    environment->watch_default = 0;
    context->environment = environment;
    context->enumerator = mja_test_device_enumerator();
    return QueryPerformanceFrequency(&context->frequency) ? 1 : 0;
}

static int mja_test_poll(mja_environment_context *context, int32_t expected_result)
{
    uint64_t qpc_100ns = 0;
    int32_t output_state = -1;
    int32_t result = mja_environment_poll(context, &qpc_100ns, &output_state);
    return result == expected_result;
}

static int mja_test_poll_output(mja_environment_context *context, int32_t expected_result, int32_t expected_output)
{
    uint64_t qpc_100ns = 0;
    int32_t output_state = -1;
    int32_t result = mja_environment_poll(context, &qpc_100ns, &output_state);
    return result == expected_result && output_state == expected_output;
}

static int mja_test_session_releases(
    unsigned index, unsigned controls, unsigned controls2, unsigned meters, unsigned peaks)
{
    const unsigned expected[3] = {controls, controls2, meters};
    unsigned interface_index;
    for (interface_index = 0; interface_index < 3; interface_index++) {
        if (mja_test_sessions[index].acquired[interface_index] != expected[interface_index] ||
            mja_test_sessions[index].released[interface_index] != expected[interface_index]) return 0;
    }
    return mja_test_sessions[index].peak_calls == peaks;
}

static int mja_test_silent_active_pid_zero(void)
{
    mja_capture_environment environment;
    mja_environment_context context;
    int result;

    mja_test_reset_fakes();
    mja_test_session_count = 1; /* Loopback can keep an Active PID0 session with a zero meter. */
    if (!mja_test_setup_environment(&environment, &context)) return 0;
    result = mja_test_poll_output(&context, 0, 0) && context.probe != NULL &&
        context.probe->session_count == 1 && context.probe->sessions[0] == 0 &&
        context.probe->external_count == 1 && context.probe->external[0] == 0 &&
        context.probe->audible_scan_count == 0 && mja_test_session_releases(0, 1, 1, 1, 1) &&
        mja_test_session_enumerator_release_calls == 1;
    mja_probe_destroy(context.probe);
    return result && mja_test_manager_release_calls == 1;
}

static int mja_test_meter_refresh_on_cache_hits(void)
{
    mja_capture_environment environment;
    mja_environment_context context;
    const float peaks[] = {1.5f, 0.0f, 0.25f}; /* Finite peaks above one remain audible. */
    const int32_t outputs[] = {1, 0, 1};
    unsigned index;
    int result = 1;

    mja_test_reset_fakes();
    mja_test_session_count = 1;
    if (!mja_test_setup_environment(&environment, &context)) return 0;
    for (index = 0; index < 3; index++) {
        mja_test_sessions[0].peak = peaks[index];
        result &= mja_test_poll_output(&context, 0, outputs[index]) && context.probe != NULL &&
            context.probe->primed && context.probe->session_count == 1 &&
            context.probe->sessions[0] == 0 && context.probe->external_count == 1 &&
            context.probe->audible_scan_count == (uint32_t)outputs[index] &&
            mja_test_snapshot_calls == 1 && mja_test_activate_calls == 1 &&
            mja_test_get_session_enumerator_calls == index + 1 &&
            mja_test_session_enumerator_release_calls == index + 1 &&
            mja_test_session_releases(0, index + 1, index + 1, index + 1, index + 1);
    }
    mja_probe_destroy(context.probe);
    return result && mja_test_manager_release_calls == 1;
}

static int mja_test_duplicate_pid_or_and_inactive(void)
{
    mja_capture_environment environment;
    mja_environment_context context;
    int result;

    mja_test_reset_fakes();
    mja_test_session_count = 3;
    mja_test_sessions[1].peak = 0.5f;
    mja_test_sessions[2].state = AudioSessionStateInactive;
    mja_test_sessions[2].process_id = GetCurrentProcessId();
    mja_test_sessions[2].peak = 1.0f;
    if (!mja_test_setup_environment(&environment, &context)) return 0;
    result = mja_test_poll_output(&context, 0, 1) && context.probe != NULL &&
        context.probe->session_count == 1 && context.probe->audible_scan_count == 1;
    /* Swap which duplicate is audible, then silence both; the inactive meter is never read. */
    mja_test_sessions[0].peak = 0.5f;
    mja_test_sessions[1].peak = 0.0f;
    result &= mja_test_poll_output(&context, 0, 1);
    mja_test_sessions[0].peak = 0.0f;
    result &= mja_test_poll_output(&context, 0, 0) && mja_test_snapshot_calls == 1 &&
        mja_test_session_releases(0, 3, 3, 3, 3) && mja_test_session_releases(1, 3, 3, 3, 3) &&
        mja_test_session_releases(2, 3, 0, 0, 0) && mja_test_session_enumerator_release_calls == 3;
    mja_probe_destroy(context.probe);
    return result && mja_test_manager_release_calls == 1;
}

static int mja_test_meter_failure_releases(void)
{
    const float invalid_peaks[] = {NAN, INFINITY, -0.25f};
    unsigned index;
    int result = 1;

    for (index = 0; index < 6; index++) {
        mja_capture_environment environment;
        mja_environment_context context;
        int32_t expected = (int32_t)ERROR_INVALID_DATA;
        mja_test_reset_fakes();
        mja_test_session_count = 1;
        if (index == 0) expected = (int32_t)(mja_test_meter_query_result = E_NOINTERFACE);
        else if (index == 1) expected = (int32_t)(mja_test_process_id_result = E_ACCESSDENIED);
        else if (index == 2) expected = (int32_t)(mja_test_peak_result = E_FAIL);
        else mja_test_sessions[0].peak = invalid_peaks[index - 3];
        if (!mja_test_setup_environment(&environment, &context)) return 0;
        result &= mja_test_poll_output(&context, expected, 0) &&
            mja_test_session_releases(0, 1, 1, index == 0 ? 0 : 1, index < 2 ? 0 : 1) &&
            mja_test_session_enumerator_release_calls == 1 && mja_test_device_release_calls == 1 &&
            mja_test_snapshot_calls == 0;
        mja_probe_destroy(context.probe);
        result &= mja_test_manager_release_calls == 1;
    }
    return result;
}

static int mja_test_power_release_event_failure(void)
{
    mja_power_owner owner;
    mja_power_errors errors;
    HANDLE expected_thread = (HANDLE)(uintptr_t)1;
    HANDLE expected_ready = (HANDLE)(uintptr_t)2;
    HANDLE expected_release = (HANDLE)(uintptr_t)3;
    HANDLE expected_exit = (HANDLE)(uintptr_t)4;
    int32_t result;

    memset(&owner, 0, sizeof(owner));
    owner.thread = expected_thread;
    owner.ready_event = expected_ready;
    owner.release_event = expected_release;
    owner.exit_event = expected_exit;
    mja_test_interception_enabled = 1;
    mja_test_set_event_failure = 1;
    mja_test_set_event_error = ERROR_ACCESS_DENIED;
    mja_test_set_event_calls = 0;
    mja_test_wait_calls = 0;
    mja_test_close_calls = 0;

    result = mja_power_release(&owner, &errors);

    mja_test_interception_enabled = 0;
    mja_test_set_event_failure = 0;
    return result == (int32_t)ERROR_ACCESS_DENIED &&
        errors.cleanup == (int32_t)ERROR_ACCESS_DENIED &&
        errors.startup == 0 && errors.wait == 0 && errors.clear == 0 &&
        mja_test_set_event_calls == 1 && mja_test_wait_calls == 0 && mja_test_close_calls == 0 &&
        owner.thread == expected_thread && owner.ready_event == expected_ready &&
        owner.release_event == expected_release && owner.exit_event == expected_exit;
}

static int mja_test_power_success_cleanup(void)
{
    mja_power_owner *owner = NULL;
    mja_power_errors errors;
    int32_t acquire_result = mja_power_acquire(&owner, &errors);
    int32_t release_result;
    if (acquire_result != 0 || owner == NULL) return 0;
    release_result = mja_power_release(owner, &errors);
    return release_result == 0 && errors.startup == 0 && errors.wait == 0 &&
        errors.clear == 0 && errors.cleanup == 0;
}

static int mja_test_active_reuse_and_invalidation(void)
{
    mja_capture_environment environment;
    mja_environment_context context;
    int result;

    mja_test_reset_fakes();
    if (!mja_test_setup_environment(&environment, &context)) return 0;
    result = mja_test_poll(&context, 0) && context.probe != NULL &&
        mja_test_activate_calls == 1 && mja_test_get_session_enumerator_calls == 1 &&
        mja_test_device_release_calls == 1;
    result = result && mja_test_poll(&context, 0) && context.probe != NULL &&
        mja_test_activate_calls == 1 && mja_test_get_session_enumerator_calls == 2 &&
        mja_test_device_release_calls == 2;

    mja_test_device_state = DEVICE_STATE_DISABLED;
    result = result && mja_test_poll(&context, (int32_t)ERROR_DEVICE_NOT_CONNECTED) &&
        context.probe == NULL && mja_test_manager_release_calls == 1 &&
        mja_test_activate_calls == 1;

    mja_test_device_state = DEVICE_STATE_ACTIVE;
    result = result && mja_test_poll(&context, 0) && context.probe != NULL &&
        mja_test_activate_calls == 2 && mja_test_get_session_enumerator_calls == 3 &&
        mja_test_manager_release_calls == 1;
    mja_probe_destroy(context.probe);
    return result && mja_test_manager_release_calls == 2 && mja_test_get_device_calls == 4;
}

static int mja_test_get_state_failure_invalidation(void)
{
    mja_capture_environment environment;
    mja_environment_context context;
    const HRESULT state_error = (HRESULT)0x88890005L;
    int result;

    mja_test_reset_fakes();
    if (!mja_test_setup_environment(&environment, &context)) return 0;
    result = mja_test_poll(&context, 0) && context.probe != NULL &&
        mja_test_activate_calls == 1 && mja_test_get_session_enumerator_calls == 1;

    mja_test_get_state_result = state_error;
    result = result && mja_test_poll(&context, (int32_t)state_error) &&
        context.probe == NULL && mja_test_manager_release_calls == 1 &&
        mja_test_activate_calls == 1 && mja_test_get_session_enumerator_calls == 1;

    mja_test_get_state_result = S_OK;
    mja_test_device_state = DEVICE_STATE_ACTIVE;
    result = result && mja_test_poll(&context, 0) && context.probe != NULL &&
        mja_test_activate_calls == 2 && mja_test_get_session_enumerator_calls == 2;
    mja_probe_destroy(context.probe);
    return result && mja_test_manager_release_calls == 2;
}

static int mja_test_session_enumerator_error_is_not_retried(void)
{
    mja_capture_environment environment;
    mja_environment_context context;
    const HRESULT session_error = (HRESULT)0x88890004L;
    unsigned calls_before_error;
    int result;

    mja_test_reset_fakes();
    if (!mja_test_setup_environment(&environment, &context)) return 0;
    result = mja_test_poll(&context, 0) && context.probe != NULL &&
        mja_test_activate_calls == 1 && mja_test_get_session_enumerator_calls == 1;
    calls_before_error = mja_test_get_session_enumerator_calls;

    mja_test_session_enumerator_result = session_error;
    result = result && mja_test_poll(&context, (int32_t)session_error) &&
        context.probe != NULL && mja_test_activate_calls == 1 &&
        mja_test_get_session_enumerator_calls == calls_before_error + 1;
    mja_probe_destroy(context.probe);
    return result && mja_test_manager_release_calls == 1;
}

static int mja_test_environment_destroy_reports_device_loss(void)
{
    mja_capture_environment *environment =
        (mja_capture_environment *)calloc(1, sizeof(*environment));
    int32_t monitor_error = 0;
    int32_t result;

    if (environment == NULL) return 0;
    mja_environment_state_init(&environment->state);
    mja_environment_state_publish(&environment->state, 0, 0, -1, 1167);
    result = mja_capture_environment_destroy(environment, &monitor_error);
    return result == 0 && monitor_error == 1167;
}

static int mja_test_environment_destroy_reports_operational_error_separately(void)
{
    mja_capture_environment *environment =
        (mja_capture_environment *)calloc(1, sizeof(*environment));
    int32_t monitor_error = 0;
    int32_t result;

    if (environment == NULL) return 0;
    mja_environment_state_init(&environment->state);
    mja_environment_state_publish(&environment->state, 0, 0, -1, (int32_t)ERROR_ACCESS_DENIED);
    result = mja_capture_environment_destroy(environment, &monitor_error);
    return result == 0 && monitor_error == (int32_t)ERROR_ACCESS_DENIED;
}

static int mja_test_environment_destroy_preserves_teardown_error(void)
{
    mja_capture_environment *environment =
        (mja_capture_environment *)calloc(1, sizeof(*environment));
    int32_t monitor_error = 0;
    int32_t result;

    if (environment == NULL) return 0;
    mja_environment_state_init(&environment->state);
    mja_environment_state_publish(&environment->state, 0, 0, -1, 1167);
    environment->ready_event = (HANDLE)(uintptr_t)1;
    mja_test_interception_enabled = 1;
    mja_test_close_calls = 0;

    result = mja_capture_environment_destroy(environment, &monitor_error);

    mja_test_interception_enabled = 0;
    mja_test_set_event_failure = 0;
    return result == (int32_t)ERROR_INVALID_HANDLE && monitor_error == 1167 &&
        mja_test_close_calls == 1;
}

static int mja_test_environment_destroy_rejects_invalid_arguments(void)
{
    mja_capture_environment *environment;
    int32_t monitor_error = 123;
    int32_t result;

    result = mja_capture_environment_destroy(NULL, &monitor_error);
    if (result != (int32_t)ERROR_INVALID_PARAMETER || monitor_error != 0) return 0;
    if (mja_capture_environment_destroy(NULL, NULL) != (int32_t)ERROR_INVALID_PARAMETER) return 0;

    environment = (mja_capture_environment *)calloc(1, sizeof(*environment));
    if (environment == NULL) return 0;
    mja_environment_state_init(&environment->state);
    result = mja_capture_environment_destroy(environment, NULL);
    free(environment);
    return result == (int32_t)ERROR_INVALID_PARAMETER;
}

static int mja_test_run(const char *name, int (*test)(void))
{
    int passed = test();
    printf("%s: %s\n", name, passed ? "PASS" : "FAIL");
    return passed;
}

int main(void)
{
    int passed = 1;
    passed &= mja_test_run("power release SetEvent failure", mja_test_power_release_event_failure);
    passed &= mja_test_run("power successful cleanup", mja_test_power_success_cleanup);
    passed &= mja_test_run("active probe reuse and invalidation", mja_test_active_reuse_and_invalidation);
    passed &= mja_test_run("GetState failure invalidation", mja_test_get_state_failure_invalidation);
    passed &= mja_test_run("session enumerator error propagation", mja_test_session_enumerator_error_is_not_retried);
    passed &= mja_test_run("silent Active PID0 session", mja_test_silent_active_pid_zero);
    passed &= mja_test_run("meter refresh on cache hits", mja_test_meter_refresh_on_cache_hits);
    passed &= mja_test_run("duplicate PID OR and inactive sessions", mja_test_duplicate_pid_or_and_inactive);
    passed &= mja_test_run("meter failures release acquired interfaces", mja_test_meter_failure_releases);
    passed &= mja_test_run("environment destroy reports device loss", mja_test_environment_destroy_reports_device_loss);
    passed &= mja_test_run("environment destroy reports operational error", mja_test_environment_destroy_reports_operational_error_separately);
    passed &= mja_test_run("environment destroy preserves teardown error", mja_test_environment_destroy_preserves_teardown_error);
    passed &= mja_test_run("environment destroy rejects invalid arguments", mja_test_environment_destroy_rejects_invalid_arguments);
    return passed ? 0 : 1;
}
