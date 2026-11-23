/*
 * Copyright 2026, Nick Kennedy
 * SPDX-License-Identifier: LGPL-2.1-or-later
 *
 * Injects UEVR (praydog/UEVR) into a running Unreal Engine game, as UEVR's own
 * frontend (UEVRInjector.exe, a .NET WPF app) does: the chosen VR runtime's DLL first,
 * then UEVRBackend.dll, each through LoadLibraryW on a remote thread, after writing
 * Frontend_RequestedRuntime into the game's UEVR config. Waits for the game's process
 * and its first visible window (docs/uevr.md).
 *
 * Usage: mwxr-uevr-inject.exe [--exe NAME.exe] [--dir UEVR_DIR] [--runtime openxr|openvr]
 *        [--delay SECONDS] [--timeout SECONDS] [--nullify-plugins] [--exit-guard DLL|0]
 *
 * Each option left out is read from MWXR_UEVR_EXE, MWXR_UEVR_DIR, MWXR_UEVR_RUNTIME,
 * MWXR_UEVR_DELAY, MWXR_UEVR_TIMEOUT, MWXR_UEVR_NULLIFY=1 and MWXR_UEVR_EXIT_GUARD, so a
 * launch can configure it through its environment alone. Paths may be Windows paths or
 * absolute Unix paths, which are taken as Z: paths. Without an exe name the first Unreal
 * game process (an exe under Binaries\Win64) is chosen. The exit guard defaults to
 * mwxr-uevr-exit-guard.dll beside this program; 0 leaves it out.
 *
 * With MWXR_UEVR_PROFILES set, a prefix with no UnrealVRMod folder yet gets a link to that
 * folder instead, so every prefix shares UEVR's settings. Wine keeps such a link as its own
 * reparse point, which only Windows programs follow; an existing folder is left alone.
 */
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0600
#include <windows.h>
#include <tlhelp32.h>
#include <shlobj.h>
#include <stdio.h>
#include <wchar.h>

static void say(const wchar_t *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fwprintf(stderr, L"mwxr-uevr: ");
    vfwprintf(stderr, fmt, ap);
    fwprintf(stderr, L"\n");
    fflush(stderr);
    va_end(ap);
}

static const wchar_t *setting(const wchar_t *value, const wchar_t *name, wchar_t *buffer, DWORD size)
{
    if (value) return value;
    if (!GetEnvironmentVariableW(name, buffer, size) || !buffer[0]) return NULL;
    return buffer;
}

/* A Unix path from the launch's environment names the same file through Z:. */
static const wchar_t *windows_path(const wchar_t *path, wchar_t *buffer, size_t size)
{
    if (!path || path[0] != L'/') return path;
    swprintf(buffer, size, L"Z:%ls", path);
    for (wchar_t *c = buffer; *c; c++) if (*c == L'/') *c = L'\\';
    return buffer;
}

/* An Unreal game's own process, as opposed to a bootstrap exe or a crash reporter. */
static BOOL unreal_game(DWORD pid, const wchar_t *name)
{
    wchar_t image[MAX_PATH], *c;
    DWORD size = MAX_PATH;
    HANDLE process;
    BOOL ok;
    if (!_wcsnicmp(name, L"CrashReport", 11) || !_wcsnicmp(name, L"UnrealCEFSubProcess", 19)) return FALSE;
    if (!(process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid))) return FALSE;
    ok = QueryFullProcessImageNameW(process, 0, image, &size);
    CloseHandle(process);
    if (!ok) return FALSE;
    for (c = image; *c; c++) *c = towlower(*c);
    return wcsstr(image, L"\\binaries\\win64\\") != NULL;
}

/* With no name, the first Unreal game process; its name is copied into found. */
static DWORD find_process(const wchar_t *exe, wchar_t *found, size_t size)
{
    DWORD pid = 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    PROCESSENTRY32W pe = { .dwSize = sizeof(pe) };
    if (snap == INVALID_HANDLE_VALUE) return 0;
    for (BOOL ok = Process32FirstW(snap, &pe); ok; ok = Process32NextW(snap, &pe))
        if (exe ? !_wcsicmp(pe.szExeFile, exe) : unreal_game(pe.th32ProcessID, pe.szExeFile)) {
            pid = pe.th32ProcessID;
            if (found) swprintf(found, size, L"%ls", pe.szExeFile);
            break;
        }
    CloseHandle(snap);
    return pid;
}

struct window_search { DWORD pid; BOOL found; };

static BOOL CALLBACK check_window(HWND hwnd, LPARAM param)
{
    struct window_search *s = (struct window_search *)param;
    DWORD pid = 0;
    RECT r;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid == s->pid && IsWindowVisible(hwnd) && GetWindowRect(hwnd, &r) &&
        r.right - r.left > 64 && r.bottom - r.top > 64) {
        s->found = TRUE;
        return FALSE;
    }
    return TRUE;
}

static HMODULE remote_module(DWORD pid, const wchar_t *name)
{
    HMODULE base = NULL;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, pid);
    MODULEENTRY32W me = { .dwSize = sizeof(me) };
    if (snap == INVALID_HANDLE_VALUE) return NULL;
    for (BOOL ok = Module32FirstW(snap, &me); ok; ok = Module32NextW(snap, &me))
        if (!_wcsicmp(me.szModule, name)) { base = me.hModule; break; }
    CloseHandle(snap);
    return base;
}

/* LoadLibraryW in the target: kernel32's base there plus the function's offset here. */
static BOOL inject(HANDLE process, DWORD pid, const wchar_t *path)
{
    HMODULE local = GetModuleHandleW(L"kernel32.dll");
    HMODULE remote = remote_module(pid, L"kernel32.dll");
    FARPROC load = GetProcAddress(local, "LoadLibraryW");
    SIZE_T size = (wcslen(path) + 1) * sizeof(wchar_t);
    LPTHREAD_START_ROUTINE start;
    void *memory;
    HANDLE thread;
    DWORD code = 0;

    if (!remote) { say(L"kernel32.dll not found in process %lu", pid); return FALSE; }
    start = (LPTHREAD_START_ROUTINE)((BYTE *)remote + ((BYTE *)load - (BYTE *)local));
    memory = VirtualAllocEx(process, NULL, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (!memory || !WriteProcessMemory(process, memory, path, size, NULL)) {
        say(L"cannot write the path into process %lu (error %lu)", pid, GetLastError());
        return FALSE;
    }
    thread = CreateRemoteThread(process, NULL, 0, start, memory, 0, NULL);
    if (!thread) {
        say(L"CreateRemoteThread failed (error %lu)", GetLastError());
        return FALSE;
    }
    WaitForSingleObject(thread, 60000);
    GetExitCodeThread(thread, &code);
    CloseHandle(thread);
    VirtualFreeEx(process, memory, 0, MEM_RELEASE);
    /* The exit code is the low half of the HMODULE: zero means LoadLibraryW failed. */
    if (!code && !remote_module(pid, wcsrchr(path, L'\\') + 1)) {
        say(L"LoadLibraryW(%ls) failed in the game", path);
        return FALSE;
    }
    say(L"loaded %ls", path);
    return TRUE;
}

static void link_profiles(const wchar_t *appdata, const wchar_t *profiles)
{
    wchar_t mod[MAX_PATH];

    swprintf(mod, MAX_PATH, L"%ls\\UnrealVRMod", appdata);
    if (GetFileAttributesW(mod) != INVALID_FILE_ATTRIBUTES) return;
    CreateDirectoryW(profiles, NULL);
    if (CreateSymbolicLinkW(mod, profiles, SYMBOLIC_LINK_FLAG_DIRECTORY))
        say(L"linked %ls to %ls", mod, profiles);
    else
        say(L"could not link %ls to %ls (error %lu); its settings stay in the prefix", mod, profiles, GetLastError());
}

/* %APPDATA%\UnrealVRMod\<exe name>\config.txt: set Frontend_RequestedRuntime, keep the rest. */
static void write_config(const wchar_t *exe, const wchar_t *runtime_dll, const wchar_t *profiles)
{
    wchar_t appdata[MAX_PATH], dir[MAX_PATH], path[MAX_PATH], tmp[MAX_PATH], stem[MAX_PATH];
    char line[4096];
    FILE *in, *out;
    wchar_t *dot;

    if (FAILED(SHGetFolderPathW(NULL, CSIDL_APPDATA, NULL, 0, appdata))) return;
    if (profiles) link_profiles(appdata, profiles);
    wcsncpy(stem, exe, MAX_PATH - 1);
    stem[MAX_PATH - 1] = 0;
    if ((dot = wcsrchr(stem, L'.'))) *dot = 0;
    swprintf(dir, MAX_PATH, L"%ls\\UnrealVRMod", appdata);
    CreateDirectoryW(dir, NULL);
    swprintf(dir, MAX_PATH, L"%ls\\UnrealVRMod\\%ls", appdata, stem);
    CreateDirectoryW(dir, NULL);
    swprintf(path, MAX_PATH, L"%ls\\config.txt", dir);
    swprintf(tmp, MAX_PATH, L"%ls\\config.txt.mwxr", dir);
    if (!(out = _wfopen(tmp, L"wb"))) return;
    if ((in = _wfopen(path, L"rb"))) {
        while (fgets(line, sizeof(line), in))
            if (strncmp(line, "Frontend_RequestedRuntime=", 26)) fputs(line, out);
        fclose(in);
    }
    fprintf(out, "Frontend_RequestedRuntime=%ls\n", runtime_dll);
    fclose(out);
    MoveFileExW(tmp, path, MOVEFILE_REPLACE_EXISTING);
    say(L"config %ls: Frontend_RequestedRuntime=%ls", path, runtime_dll);
}

int wmain(int argc, wchar_t **argv)
{
    const wchar_t *exe = NULL, *dir = NULL, *runtime = NULL, *exit_guard = NULL, *delay_s = NULL, *timeout_s = NULL;
    wchar_t exe_env[MAX_PATH], dir_env[MAX_PATH], dir_win[MAX_PATH], runtime_env[16], guard_env[MAX_PATH];
    wchar_t guard_win[MAX_PATH], number[16], name[MAX_PATH], *slash;
    wchar_t profiles_env[MAX_PATH], profiles_win[MAX_PATH];
    const wchar_t *profiles;
    int delay, timeout, nullify = 0;
    const wchar_t *runtime_dll;
    wchar_t path[MAX_PATH];
    struct window_search search = { 0 };
    HANDLE process;
    DWORD pid = 0;
    int waited;

    for (int i = 1; i < argc; i++) {
        if (!wcscmp(argv[i], L"--exe") && i + 1 < argc) exe = argv[++i];
        else if (!wcscmp(argv[i], L"--dir") && i + 1 < argc) dir = argv[++i];
        else if (!wcscmp(argv[i], L"--runtime") && i + 1 < argc) runtime = argv[++i];
        else if (!wcscmp(argv[i], L"--delay") && i + 1 < argc) delay_s = argv[++i];
        else if (!wcscmp(argv[i], L"--timeout") && i + 1 < argc) timeout_s = argv[++i];
        else if (!wcscmp(argv[i], L"--nullify-plugins")) nullify = 1;
        else if (!wcscmp(argv[i], L"--exit-guard") && i + 1 < argc) exit_guard = argv[++i];
        else { say(L"unknown argument %ls", argv[i]); return 2; }
    }
    exe = setting(exe, L"MWXR_UEVR_EXE", exe_env, MAX_PATH);
    dir = windows_path(setting(dir, L"MWXR_UEVR_DIR", dir_env, MAX_PATH), dir_win, MAX_PATH);
    runtime = setting(runtime, L"MWXR_UEVR_RUNTIME", runtime_env, 16);
    if (!runtime) runtime = L"openxr";
    delay_s = setting(delay_s, L"MWXR_UEVR_DELAY", number, 16);
    delay = delay_s ? _wtoi(delay_s) : 5;
    timeout_s = setting(timeout_s, L"MWXR_UEVR_TIMEOUT", number, 16);
    timeout = timeout_s ? _wtoi(timeout_s) : 300;
    if (!nullify && GetEnvironmentVariableW(L"MWXR_UEVR_NULLIFY", number, 16) && !wcscmp(number, L"1")) nullify = 1;
    exit_guard = setting(exit_guard, L"MWXR_UEVR_EXIT_GUARD", guard_env, MAX_PATH);
    profiles = windows_path(setting(NULL, L"MWXR_UEVR_PROFILES", profiles_env, MAX_PATH), profiles_win, MAX_PATH);
    if (!exit_guard && GetModuleFileNameW(NULL, guard_env, MAX_PATH) && (slash = wcsrchr(guard_env, L'\\'))) {
        swprintf(slash + 1, MAX_PATH - (slash + 1 - guard_env), L"mwxr-uevr-exit-guard.dll");
        if (GetFileAttributesW(guard_env) != INVALID_FILE_ATTRIBUTES) exit_guard = guard_env;
    }
    if (exit_guard && !wcscmp(exit_guard, L"0")) exit_guard = NULL;
    exit_guard = windows_path(exit_guard, guard_win, MAX_PATH);
    if (!dir) {
        say(L"usage: mwxr-uevr-inject.exe [--exe NAME.exe] --dir UEVR_DIR [--runtime openxr|openvr] "
            L"[--delay S] [--timeout S] [--nullify-plugins] [--exit-guard DLL|0], or the MWXR_UEVR_* variables");
        return 2;
    }
    if (!wcscmp(runtime, L"openxr")) runtime_dll = L"openxr_loader.dll";
    else if (!wcscmp(runtime, L"openvr")) runtime_dll = L"openvr_api.dll";
    else { say(L"--runtime must be openxr or openvr"); return 2; }

    for (waited = 0; waited < timeout * 4 && !(pid = find_process(exe, name, MAX_PATH)); waited++) Sleep(250);
    if (!pid) { say(L"%ls did not start within %d s", exe ? exe : L"an Unreal game (Binaries\\Win64)", timeout); return 1; }
    if (!exe) exe = name;
    say(L"%ls is process %lu", exe, pid);
    search.pid = pid;
    for (; waited < timeout * 4; waited++) {
        EnumWindows(check_window, (LPARAM)&search);
        if (search.found || !find_process(exe, NULL, 0)) break;
        Sleep(250);
    }
    if (!search.found) { say(L"no window from %ls; not injecting", exe); return 1; }
    say(L"window up; injecting in %d s", delay);
    Sleep(delay * 1000);

    process = OpenProcess(PROCESS_CREATE_THREAD | PROCESS_QUERY_INFORMATION | PROCESS_VM_OPERATION |
                          PROCESS_VM_WRITE | PROCESS_VM_READ | SYNCHRONIZE, FALSE, pid);
    if (!process) { say(L"OpenProcess(%lu) failed (error %lu)", pid, GetLastError()); return 1; }
    write_config(exe, runtime_dll, profiles);
    /* Before UEVR, so that its crash on quit is caught (uevr_exit_guard.c). */
    if (exit_guard) inject(process, pid, exit_guard);
    if (nullify) {
        swprintf(path, MAX_PATH, L"%ls\\UEVRPluginNullifier.dll", dir);
        inject(process, pid, path);
    }
    swprintf(path, MAX_PATH, L"%ls\\%ls", dir, runtime_dll);
    if (!inject(process, pid, path)) return 1;
    swprintf(path, MAX_PATH, L"%ls\\UEVRBackend.dll", dir);
    if (!inject(process, pid, path)) return 1;
    say(L"UEVR injected into %ls (%ls); its menu opens with Insert", exe, runtime);
    CloseHandle(process);
    return 0;
}
