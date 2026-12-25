/*
 * rvpn_launcher.exe - Loads adapter_hook.dll then becomes RvControlSvc.exe
 * Usage: wine rvpn_launcher.exe /run
 */
#include <windows.h>
#include <stdio.h>

int main(int argc, char *argv[])
{
    char exe_dir[MAX_PATH];
    char exe_path[MAX_PATH];
    char cmdline[1024];
    char dll_path_buf[MAX_PATH];
    int i;
    STARTUPINFOA si;
    PROCESS_INFORMATION pi;
    DWORD exit_code = 1;

    memset(&si, 0, sizeof(si));
    si.cb = sizeof(si);
    memset(&pi, 0, sizeof(pi));

    /* Resolve directory of this exe */
    if (!GetModuleFileNameA(NULL, exe_dir, MAX_PATH)) {
        fprintf(stderr, "rvpn_launcher: GetModuleFileNameA failed: %lu\n", GetLastError());
        return 1;
    }
    { char *p = strrchr(exe_dir, '\\'); if (p) *p = '\0'; }

    if (snprintf(exe_path, sizeof(exe_path), "%s\\RvControlSvc.exe", exe_dir) >= (int)sizeof(exe_path)) {
        fprintf(stderr, "rvpn_launcher: executable path too long\n");
        return 1;
    }
    if (snprintf(cmdline, sizeof(cmdline), "\"%s\"", exe_path) >= (int)sizeof(cmdline)) {
        fprintf(stderr, "rvpn_launcher: command line too long\n");
        return 1;
    }

    /* Build command line with original args (with bounds checking) */
    for (i = 1; i < argc; i++) {
        size_t current_len = strlen(cmdline);
        size_t arg_len = strlen(argv[i]);
        size_t space_needed = arg_len + 1; /* +1 for space */
        
        if (current_len + space_needed >= sizeof(cmdline)) {
            fprintf(stderr, "Error: Command line too long (max %zu bytes)\n", sizeof(cmdline));
            return 1;
        }
        
        strcat(cmdline, " ");
        strcat(cmdline, argv[i]);
    }

    /* Create the service process suspended.
     * bInheritHandles=TRUE so the child's stderr (Wine +seh crash backtrace)
     * flows to our stdout/stderr → /tmp/radmin_service.log when WINEDEBUG
     * exposes the seh channel. */
    if (!CreateProcessA(exe_path, cmdline, NULL, NULL, TRUE,
                        CREATE_SUSPENDED, NULL, exe_dir, &si, &pi)) {
        fprintf(stderr, "CreateProcess failed: %lu\n", GetLastError());
        return 1;
    }

    /* Inject adapter_hook.dll before resuming the service. Running unhooked
     * fails on adapter discovery and RegSetKeySecurity, so abort on failure. */
    {
        if (snprintf(dll_path_buf, sizeof(dll_path_buf), "%s\\adapter_hook.dll", exe_dir) >= (int)sizeof(dll_path_buf)) {
            fprintf(stderr, "rvpn_launcher: DLL path too long\n");
            goto inject_fail;
        }
        const char *dll_path = dll_path_buf;
        SIZE_T path_len = strlen(dll_path) + 1;
        LPVOID remote_str;
        HANDLE remote_thread;
        FARPROC loadlib;
        DWORD wait_rc, mod_ret = 0;

        /* Allocate memory in target for DLL path string */
        remote_str = VirtualAllocEx(pi.hProcess, NULL, path_len,
                                     MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        if (!remote_str) {
            fprintf(stderr, "rvpn_launcher: VirtualAllocEx failed: %lu\n", GetLastError());
            goto inject_fail;
        }

        /* Write DLL path */
        if (!WriteProcessMemory(pi.hProcess, remote_str, dll_path, path_len, NULL)) {
            fprintf(stderr, "rvpn_launcher: WriteProcessMemory failed: %lu\n", GetLastError());
            VirtualFreeEx(pi.hProcess, remote_str, 0, MEM_RELEASE);
            goto inject_fail;
        }

        /* Get LoadLibraryA address (same in all processes) */
        loadlib = GetProcAddress(GetModuleHandleA("kernel32.dll"), "LoadLibraryA");
        if (!loadlib) {
            fprintf(stderr, "rvpn_launcher: GetProcAddress(LoadLibraryA) failed\n");
            VirtualFreeEx(pi.hProcess, remote_str, 0, MEM_RELEASE);
            goto inject_fail;
        }

        /* Create remote thread to call LoadLibraryA(dll_path) */
        remote_thread = CreateRemoteThread(pi.hProcess, NULL, 0,
                                           (LPTHREAD_START_ROUTINE)(void *)loadlib,
                                           remote_str, 0, NULL);
        if (!remote_thread) {
            fprintf(stderr, "rvpn_launcher: CreateRemoteThread failed: %lu\n", GetLastError());
            VirtualFreeEx(pi.hProcess, remote_str, 0, MEM_RELEASE);
            goto inject_fail;
        }

        /* Allow generous time for cold Rosetta 2 JIT translation on macOS. */
        wait_rc = WaitForSingleObject(remote_thread, 30000);
        if (wait_rc != WAIT_OBJECT_0) {
            fprintf(stderr, "rvpn_launcher: adapter_hook.dll injection wait failed (rc=%lu)\n", wait_rc);
            CloseHandle(remote_thread);
            /* Do NOT free remote_str while remote_thread may still be reading it;
             * TerminateProcess below tears down the whole address space. */
            goto inject_fail;
        }
        GetExitCodeThread(remote_thread, &mod_ret);
        CloseHandle(remote_thread);

        /* Safe to reclaim now: LoadLibraryA has returned. */
        VirtualFreeEx(pi.hProcess, remote_str, 0, MEM_RELEASE);

        if (mod_ret == 0) {
            fprintf(stderr, "rvpn_launcher: LoadLibraryA(\"%s\") returned NULL\n", dll_path);
            goto inject_fail;
        }
    }

    /* Resume the main thread */
    ResumeThread(pi.hThread);

    /* Wait for the service to exit and propagate its exit code */
    WaitForSingleObject(pi.hProcess, INFINITE);
    if (!GetExitCodeProcess(pi.hProcess, &exit_code))
        exit_code = 1;

    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return (int)exit_code;

inject_fail:
    TerminateProcess(pi.hProcess, 1);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return 1;
}
